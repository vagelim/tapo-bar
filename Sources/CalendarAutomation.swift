import Foundation

struct CalendarMeeting: Equatable {
    let key: String
    let start: Date
    let end: Date

    static func instanceKey(calendar: String, event: String, start: Date) -> String {
        let parts = [calendar, event, String(start.timeIntervalSinceReferenceDate)]
        return parts.map { "\($0.utf8.count):\($0)" }.joined()
    }
}

enum MeetingSchedule {
    static func current(_ meetings: [CalendarMeeting], at now: Date) -> [CalendarMeeting] {
        meetings.filter { $0.start <= now && now < $0.end }
    }

    static func eligible(_ meetings: [CalendarMeeting], suppressed: [String: Date], at now: Date) -> [CalendarMeeting] {
        current(meetings, at: now).filter { suppressed[$0.key] == nil }
    }

    static func pruned(_ suppressed: [String: Date], at now: Date) -> [String: Date] {
        suppressed.filter { $0.value > now }
    }
}

#if !CALENDAR_SCHEDULE_TEST
import AppKit
import Combine
import EventKit
import SwiftUI

@MainActor
final class CalendarAutomation: ObservableObject {
    private struct Restoration: Codable {
        let host: String
        let preset: LightPreset
        var appliedPreset: UUID?
    }

    private struct Settings: Codable {
        var enabled = false
        var calendars: Set<String> = []
        var preset: UUID?
        var suppressed: [String: Date] = [:]
        var restoration: Restoration?
    }

    @Published private(set) var enabled = false
    @Published private(set) var calendarIDs: Set<String> = []
    @Published private(set) var presetID: UUID?
    @Published private(set) var calendars: [EKCalendar] = []
    @Published private(set) var error: String?
    @Published private(set) var hasPendingRestoration = false
    @Published private(set) var hasCurrentMeetings = false
    @Published private(set) var authorized = false
    @Published private(set) var working = false

    private let store: BulbStore
    private let events = EKEventStore()
    private let defaults: UserDefaults
    private let meetingProvider: ((Date) throws -> [CalendarMeeting])?
    private let settingsKey = "calendarAutomation.v1"
    private var settings = Settings()
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var boundaryTimer: Timer?
    private var worker: Task<Void, Never>?
    private var dirty = false
    private var revision = 0
    private var stopped = false
    private var stopRequested = false
    private var started = false
    private var failed = false
    private var readFailed = false
    private var currentMeetings: [String: Date] = [:]
    private var previousKeys: Set<String> = []
    private var previousWanted: Bool?

    init(store: BulbStore, defaults: UserDefaults = .standard, meetingProvider: ((Date) throws -> [CalendarMeeting])? = nil) {
        self.store = store
        self.defaults = defaults
        self.meetingProvider = meetingProvider
        if let data = defaults.data(forKey: settingsKey) {
            do { settings = try JSONDecoder().decode(Settings.self, from: data) }
            catch { self.error = "Calendar settings could not be read. \(error.localizedDescription)"; readFailed = true }
        }
        settings.restoration?.appliedPreset = nil
        publish()
        refreshPermission()
    }

    func protectsPreset(_ id: UUID) -> Bool {
        settings.preset == id && (settings.enabled || settings.restoration != nil)
    }

    func start() {
        guard !started, !stopped else { return }
        started = true
        observers.append(NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.enqueue() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.enqueue() }
        })
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.enqueue() }
        }
        enqueue()
    }

    func setEnabled(_ value: Bool) {
        guard !stopped else { return }
        settings.enabled = value
        changed()
    }

    func setPreset(_ id: UUID?) {
        guard !stopped else { return }
        settings.preset = id
        changed()
    }

    func setCalendar(_ id: String, selected: Bool) {
        guard !stopped else { return }
        if selected { settings.calendars.insert(id) } else { settings.calendars.remove(id) }
        changed()
    }

    func grantAccess() {
        let completion: (Bool, Error?) -> Void = { [weak self] granted, failure in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.refreshPermission()
                if !granted { self.error = failure?.localizedDescription ?? "Calendar access was not granted. Allow access in System Settings > Privacy & Security > Calendars." }
                self.changed()
            }
        }
        if #available(macOS 14.0, *) {
            events.requestFullAccessToEvents(completion: completion)
        } else {
            events.requestAccess(to: .event, completion: completion)
        }
    }

    func retry() {
        guard !stopped else { return }
        failed = false
        readFailed = false
        error = nil
        enqueue()
    }

    func stopCurrentMeetings() {
        guard !stopped else { return }
        revision += 1
        do { try suppressCurrent() }
        catch {
            for (key, end) in currentMeetings { settings.suppressed[key] = end }
            settings.restoration = nil
            self.error = error.localizedDescription
            persist()
        }
        failed = false
        readFailed = false
        enqueue()
    }

    func shutdown() async {
        guard !stopped else { return }
        stopped = true
        revision += 1
        timer?.invalidate()
        boundaryTimer?.invalidate()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        await worker?.value
        if stopRequested {
            do { try suppressCurrent() }
            catch { self.error = error.localizedDescription; return }
        }
        if settings.restoration != nil { await restore() }
    }

    private func publish() {
        enabled = settings.enabled
        calendarIDs = settings.calendars
        presetID = settings.preset
        hasPendingRestoration = settings.restoration != nil
    }

    private func persist() {
        do {
            defaults.set(try JSONEncoder().encode(settings), forKey: settingsKey)
            defaults.synchronize()
        } catch {
            self.error = "Could not save calendar automation: \(error.localizedDescription)"
            failed = true
        }
        publish()
    }

    private func changed() {
        revision += 1
        failed = false
        readFailed = false
        error = nil
        persist()
        enqueue()
    }

    private func refreshPermission() {
        if meetingProvider != nil { authorized = true; return }
        if #available(macOS 14.0, *) {
            authorized = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        } else {
            authorized = EKEventStore.authorizationStatus(for: .event) == .authorized
        }
        calendars = authorized ? events.calendars(for: .event).sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending } : []
    }

    private func enqueue() {
        guard !stopped else { return }
        dirty = true
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            self.working = true
            while self.dirty && !self.stopped {
                self.dirty = false
                await self.reconcile()
            }
            self.working = false
            self.worker = nil
        }
    }

    func evaluate() async {
        enqueue()
        await worker?.value
    }

    private func meetings(at now: Date) throws -> [CalendarMeeting] {
        if let meetingProvider { return try meetingProvider(now) }
        refreshPermission()
        guard authorized else { throw AppFailure(message: "Calendar read access is required. Grant access, then Retry.") }
        let selected = calendars.filter { settings.calendars.contains($0.calendarIdentifier) }
        guard !selected.isEmpty else {
            if !settings.calendars.isEmpty { throw AppFailure(message: "The selected calendars are unavailable. Choose calendars, then Retry.") }
            return []
        }
        let end = now.addingTimeInterval(86400)
        let predicate = events.predicateForEvents(withStart: now, end: end, calendars: selected)
        let meetings = events.events(matching: predicate).compactMap { event -> CalendarMeeting? in
            guard !event.isAllDay, event.availability == .busy, event.status != .canceled,
                  !event.attendeesContainsDeclinedSelf,
                  let start = event.startDate, let end = event.endDate, end > start else { return nil }
            let identity = event.calendarItemExternalIdentifier ?? event.eventIdentifier ?? event.calendarItemIdentifier
            return CalendarMeeting(key: CalendarMeeting.instanceKey(calendar: event.calendar.calendarIdentifier, event: identity, start: start), start: start, end: end)
        }
        boundaryTimer?.invalidate()
        if let next = meetings.flatMap({ [$0.start, $0.end] }).filter({ $0 > now }).min() {
            boundaryTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in self?.enqueue() }
            }
        }
        return meetings
    }

    private func suppressCurrent() throws {
        let now = Date()
        for meeting in MeetingSchedule.current(try meetings(at: now), at: now) {
            settings.suppressed[meeting.key] = meeting.end
        }
        settings.restoration = nil
        stopRequested = false
        failed = false
        error = nil
        persist()
    }

    private func reconcile() async {
        if stopRequested {
            guard !readFailed else { return }
            do { try suppressCurrent() }
            catch { self.error = error.localizedDescription; readFailed = true; return }
        }
        if !settings.enabled {
            if settings.restoration != nil && !failed { await restore() }
            return
        }
        guard !readFailed else { return }
        let now = Date()
        let meetings: [CalendarMeeting]
        do { meetings = try self.meetings(at: now) }
        catch { self.error = error.localizedDescription; readFailed = true; return }
        let current = MeetingSchedule.current(meetings, at: now)
        currentMeetings = Dictionary(current.map { ($0.key, $0.end) }, uniquingKeysWith: max)
        let keys = Set(current.map(\.key))
        hasCurrentMeetings = !current.isEmpty
        let eligible = MeetingSchedule.eligible(meetings, suppressed: settings.suppressed, at: now)
        let wanted = !eligible.isEmpty
        let newMeeting = !keys.subtracting(previousKeys).isEmpty
        if newMeeting || (previousWanted == true && !wanted) { failed = false; error = nil }
        previousKeys = keys
        previousWanted = wanted
        var updatedSuppression = settings.suppressed
        for meeting in current where updatedSuppression[meeting.key] != nil {
            updatedSuppression[meeting.key] = meeting.end
        }
        let pruned = MeetingSchedule.pruned(updatedSuppression, at: now)
        if pruned != settings.suppressed { settings.suppressed = pruned; persist() }
        guard !failed else { return }
        guard wanted else {
            if settings.restoration != nil { await restore() }
            return
        }
        guard let id = settings.preset, let preset = store.presets.first(where: { $0.id == id }) else {
            fail("Choose an available meeting preset.")
            return
        }
        if settings.restoration?.appliedPreset == id { return }
        let version = revision
        do {
            if settings.restoration == nil {
                let host = store.selectedHost
                guard !host.isEmpty else { throw AppFailure(message: "Connect a bulb, then Retry calendar automation.") }
                let bulb = try await store.automationState(host: host)
                guard revision == version, !stopped else { return }
                settings.restoration = Restoration(host: host, preset: LightPreset(name: "Before calendar automation", bulb: bulb))
                persist()
                guard !failed else { return }
            }
            guard let restoration = settings.restoration, revision == version, !stopped else { return }
            guard !MeetingSchedule.eligible(meetings, suppressed: settings.suppressed, at: Date()).isEmpty else {
                dirty = true
                return
            }
            try await store.automationApply(preset, host: restoration.host)
            settings.restoration?.appliedPreset = id
            persist()
        } catch {
            if revision == version { fail(error.localizedDescription) }
        }
    }

    private func restore() async {
        guard let restoration = settings.restoration else { return }
        let version = revision
        do {
            try await store.automationApply(restoration.preset, host: restoration.host)
            settings.restoration = nil
            error = nil
            failed = false
            persist()
        } catch {
            if revision == version { fail("Could not restore the bulb: \(error.localizedDescription)") }
        }
    }

    private func fail(_ message: String) {
        error = message
        failed = true
    }
}

private extension EKEvent {
    var attendeesContainsDeclinedSelf: Bool {
        attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
    }
}

struct CalendarAutomationView: View {
    @ObservedObject var automation: CalendarAutomation
    @ObservedObject var store: BulbStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Calendar automation", isOn: Binding(get: { automation.enabled }, set: { automation.setEnabled($0) }))
            if !automation.authorized {
                Button("Grant Calendar Access") { automation.grantAccess() }
            }
            if automation.enabled {
                Text("Apply one preset during timed, busy meetings in these calendars.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(automation.calendars, id: \.calendarIdentifier) { calendar in
                    Toggle("\(calendar.title) — \(calendar.source.title)", isOn: Binding(
                        get: { automation.calendarIDs.contains(calendar.calendarIdentifier) },
                        set: { automation.setCalendar(calendar.calendarIdentifier, selected: $0) }
                    ))
                }
                Picker("Meeting preset", selection: Binding(get: { automation.presetID }, set: { automation.setPreset($0) })) {
                    Text("Choose a preset").tag(Optional<UUID>.none)
                    ForEach(store.presets) { preset in Text(preset.name).tag(Optional(preset.id)) }
                }
            }
            if automation.hasCurrentMeetings || automation.hasPendingRestoration {
                Button("Stop for Current Meetings (Leave Light)") { automation.stopCurrentMeetings() }
            }
            if automation.hasPendingRestoration {
                Text("Original bulb state is saved for restoration. Bulb switching is locked.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = automation.error {
                Text(error).font(.caption).foregroundStyle(.red)
                Button("Retry") { automation.retry() }
            }
        }
    }
}
#endif
