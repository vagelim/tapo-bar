import Combine
import Foundation

// Compile with Sources/CalendarAutomation.swift (without CALENDAR_SCHEDULE_TEST).
struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Bulb {
    let isOn: Bool
    let brightness: Int?
    let temperature: Int?
    let hue: Int?
    let saturation: Int?

    init(isOn: Bool = true, brightness: Int, temperature: Int? = 3000,
         hue: Int? = nil, saturation: Int? = nil) {
        self.isOn = isOn
        self.brightness = brightness
        self.temperature = temperature
        self.hue = hue
        self.saturation = saturation
    }
}

struct LightPreset: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let isOn: Bool
    let brightness: Int?
    let temperature: Int?
    let hue: Int?
    let saturation: Int?

    init(name: String, bulb: Bulb) {
        id = UUID()
        self.name = name
        isOn = bulb.isOn
        brightness = bulb.brightness.map { max(1, $0) }
        let white = (bulb.temperature ?? 0) > 0
        temperature = white ? bulb.temperature : nil
        hue = white ? nil : bulb.hue
        saturation = white ? nil : bulb.saturation
    }

    var values: [String: Any] {
        var result: [String: Any] = ["isOn": isOn]
        if let brightness { result["brightness"] = brightness }
        if let temperature { result["temperature"] = temperature }
        if let hue, let saturation {
            result["hue"] = hue
            result["saturation"] = saturation
        }
        return result
    }
}

@MainActor
final class BulbStore: ObservableObject {
    enum Operation: Equatable {
        case capture(String)
        case apply(String, LightPreset)
    }

    @Published var presets: [LightPreset] = []
    @Published var selectedHost = "test-bulb"
    var bulb = Bulb(isOn: false, brightness: 23)
    var operations: [Operation] = []
    var captureFailures = 0
    var applyFailures = 0
    var beforeApply: ((LightPreset) throws -> Void)?

    func automationState(host: String) async throws -> Bulb {
        operations.append(.capture(host))
        await Task.yield()
        if captureFailures > 0 {
            captureFailures -= 1
            throw AppFailure(message: "Injected capture failure")
        }
        return bulb
    }

    func automationApply(_ preset: LightPreset, host: String) async throws {
        operations.append(.apply(host, preset))
        try beforeApply?(preset)
        await Task.yield()
        if applyFailures > 0 {
            applyFailures -= 1
            throw AppFailure(message: "Injected apply failure")
        }
        bulb = Bulb(isOn: preset.isOn, brightness: preset.brightness ?? 1,
                    temperature: preset.temperature, hue: preset.hue, saturation: preset.saturation)
    }
}

@MainActor
private final class Meetings {
    var events: [CalendarMeeting] = []
    var failure: String?
    var reads = 0

    func provide() throws -> [CalendarMeeting] {
        reads += 1
        if let failure { throw AppFailure(message: failure) }
        return events
    }

    func current(_ key: String) -> CalendarMeeting {
        let now = Date()
        return CalendarMeeting(key: key, start: now.addingTimeInterval(-3600),
                               end: now.addingTimeInterval(3600))
    }
}

@MainActor
private final class Fixture {
    let suite = "CalendarAutomationLifecycleTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store = BulbStore()
    let meetings = Meetings()
    let preset = LightPreset(name: "Meeting", bulb: Bulb(brightness: 85, temperature: 5000))
    var automation: CalendarAutomation

    init(rawSettings: [String: Any]? = nil) throws {
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        if let rawSettings {
            defaults.set(try JSONSerialization.data(withJSONObject: rawSettings), forKey: "calendarAutomation.v1")
        }
        store.presets = [preset]
        let source = meetings
        automation = CalendarAutomation(store: store, defaults: defaults, meetingProvider: { _ in try source.provide() })
    }

    func activate() async {
        automation.setCalendar("work", selected: true)
        automation.setPreset(preset.id)
        automation.setEnabled(true)
        meetings.events = [meetings.current("first")]
        await automation.evaluate()
    }

    func restart() {
        // evaluate() has drained the worker; start() is never called, so there are no timers.
        // Skip graceful shutdown to model process loss without restoring/overwriting persisted state.
        let source = meetings
        automation = CalendarAutomation(store: store, defaults: defaults, meetingProvider: { _ in try source.provide() })
    }

    func savedSettings() throws -> [String: Any] {
        guard let data = defaults.data(forKey: "calendarAutomation.v1"),
              let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "Settings were not persisted")
        }
        return settings
    }

    func cleanUp() async {
        store.beforeApply = nil
        await automation.shutdown()
        defaults.removePersistentDomain(forName: suite)
    }
}

@main
struct CalendarAutomationLifecycleTests {
    @MainActor
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        if !condition() { throw AppFailure(message: "\(file):\(line): \(message)") }
    }

    @MainActor
    private static func sameValues(_ preset: LightPreset, _ bulb: Bulb) -> Bool {
        NSDictionary(dictionary: preset.values).isEqual(to: LightPreset(name: "Expected", bulb: bulb).values)
    }

    @MainActor
    private static func run(_ name: String, rawSettings: [String: Any]? = nil,
                            _ body: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture(rawSettings: rawSettings)
        do {
            try await body(fixture)
            await fixture.cleanUp()
            print("PASS \(name)")
        } catch {
            await fixture.cleanUp()
            throw error
        }
    }

    @MainActor
    static func main() async throws {
        try await run("capture is persisted before apply; polls and overlaps do not reapply") { f in
            let original = f.store.bulb
            f.store.beforeApply = { _ in
                let saved = try f.savedSettings()
                guard let restoration = saved["restoration"] as? [String: Any],
                      restoration["host"] as? String == f.store.selectedHost,
                      let preset = restoration["preset"] as? [String: Any],
                      preset["brightness"] as? Int == original.brightness else {
                    throw AppFailure(message: "Original state must be persisted before applying")
                }
            }
            await f.activate()
            try check(f.store.operations == [.capture("test-bulb"), .apply("test-bulb", f.preset)],
                      "Capture must precede exactly one meeting apply")
            try check(f.automation.hasPendingRestoration, "Capture must be retained")
            for _ in 0..<3 { await f.automation.evaluate() }
            f.meetings.events.append(f.meetings.current("overlap"))
            await f.automation.evaluate()
            f.meetings.events.removeFirst()
            await f.automation.evaluate()
            try check(f.store.operations.count == 2, "Polling and overlapping events must not reapply")
            f.store.beforeApply = nil
        }

        try await run("manual adjustments are ignored until end restores original state") { f in
            let original = f.store.bulb
            await f.activate()
            let manual = Bulb(brightness: 41, temperature: 0, hue: 120, saturation: 70)
            f.store.bulb = manual
            await f.automation.evaluate()
            try check(f.store.operations.count == 2 && f.store.bulb.brightness == 41,
                      "Manual changes must not trigger capture or apply")
            f.meetings.events = []
            await f.automation.evaluate()
            guard case let .apply(host, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected restoration apply")
            }
            try check(host == "test-bulb" && sameValues(restored, original), "Restore original values and host")
            try check(f.store.operations.count == 3 && !f.automation.hasPendingRestoration,
                      "End must restore once and clear saved state")
            await f.automation.evaluate()
            try check(f.store.operations.count == 3, "Idle polls must not restore again")
        }

        try await run("stop leaves light; later start captures fresh state") { f in
            await f.activate()
            f.automation.stopCurrentMeetings()
            await f.automation.evaluate()
            try check(f.store.operations.count == 2 && f.store.bulb.brightness == 85,
                      "Stop must leave meeting light unchanged")
            try check(!f.automation.hasPendingRestoration, "Stop must discard restoration")
            await f.automation.evaluate()
            try check(f.store.operations.count == 2, "Stopped current event must remain suppressed")
            let fresh = Bulb(brightness: 39, temperature: 2700)
            f.store.bulb = fresh
            f.meetings.events.append(f.meetings.current("new-start"))
            await f.automation.evaluate()
            try check(f.store.operations.count == 4, "New event must capture and apply despite old suppressed event")
            try check(f.store.operations[2] == .capture("test-bulb"), "Reactivation requires fresh capture")
            f.meetings.events = []
            await f.automation.evaluate()
            guard case let .apply(_, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected fresh restoration")
            }
            try check(sameValues(restored, fresh), "Restore fresh capture, not original pre-stop state")
        }

        try await run("explicit Stop persists across restart and suppresses every current overlap") { f in
            await f.activate()
            let overlap = f.meetings.current("overlap")
            // Stop must query all current events, including one not yet observed by a poll.
            f.meetings.events.append(overlap)
            f.automation.stopCurrentMeetings()
            await f.automation.evaluate()
            let saved = try f.savedSettings()
            let suppressed = saved["suppressed"] as? [String: Any]
            try check(Set(suppressed?.keys.map { $0 } ?? []) == ["first", "overlap"],
                      "Stop must persist suppression for all current events")
            try check(saved["restoration"] == nil, "Explicit Stop must persist removal of restoration")
            f.restart()
            try check(f.automation.enabled && !f.automation.hasPendingRestoration,
                      "Restart must load enabled but explicitly stopped state")
            for _ in 0..<3 { await f.automation.evaluate() }
            f.meetings.events = [overlap]
            await f.automation.evaluate()
            try check(f.store.operations.count == 2 && f.store.bulb.brightness == 85,
                      "Both stopped overlaps must remain suppressed after restart")
            f.meetings.events = []
            await f.automation.evaluate()
            try check(f.store.operations.count == 2, "Stopped meetings ending must not restore")
            f.meetings.events = [f.meetings.current("later")]
            await f.automation.evaluate()
            try check(f.store.operations == [.capture("test-bulb"), .apply("test-bulb", f.preset),
                                              .capture("test-bulb"), .apply("test-bulb", f.preset)],
                      "A distinct later meeting must still capture and apply after restart")
        }

        try await run("restart reapplies active meeting without replacing persisted original capture") { f in
            let original = f.store.bulb
            await f.activate()
            f.store.bulb = Bulb(brightness: 42, temperature: 2700)
            f.restart()
            try check(f.automation.hasPendingRestoration, "Restart must load pending restoration")
            await f.automation.evaluate()
            try check(f.store.operations == [.capture("test-bulb"), .apply("test-bulb", f.preset),
                                              .apply("test-bulb", f.preset)],
                      "Active restart must reapply meeting preset without recapture")
            for _ in 0..<3 { await f.automation.evaluate() }
            try check(f.store.operations.count == 3, "Restart reapply must happen only once")
            f.meetings.events = []
            await f.automation.evaluate()
            guard case let .apply(host, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected persisted restoration after restart")
            }
            try check(host == "test-bulb" && sameValues(restored, original),
                      "Event end after restart must restore pre-meeting values, not restart values")
            let saved = try f.savedSettings()
            try check(f.store.operations.count == 4 && !f.automation.hasPendingRestoration && saved["restoration"] == nil,
                      "Successful restart restoration must clear persisted capture")
        }

        try await run("restart restores immediately when persisted meeting has already ended") { f in
            let original = f.store.bulb
            await f.activate()
            f.meetings.events = []
            f.restart()
            await f.automation.evaluate()
            guard case let .apply(host, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected restoration for event gone during restart")
            }
            try check(f.store.operations.count == 3 && host == "test-bulb" && sameValues(restored, original),
                      "Restart with no event must restore without recapture or meeting apply")
            await f.automation.evaluate()
            try check(f.store.operations.count == 3 && !f.automation.hasPendingRestoration,
                      "Restart restoration must be one-shot")
        }

        try await run("preset changes reapply while active but do not resume stopped meetings") { f in
            let original = f.store.bulb
            let alternate = LightPreset(name: "Alternate", bulb: Bulb(brightness: 61, temperature: 3200))
            f.store.presets.append(alternate)
            await f.activate()
            f.automation.setPreset(alternate.id)
            await f.automation.evaluate()
            try check(f.store.operations == [.capture("test-bulb"), .apply("test-bulb", f.preset),
                                              .apply("test-bulb", alternate)],
                      "Active preset change must apply new preset without recapturing")
            f.meetings.events = []
            await f.automation.evaluate()
            guard case let .apply(_, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected original restoration after preset change")
            }
            try check(sameValues(restored, original), "Preset change must preserve original capture")
            f.meetings.events = [f.meetings.current("stopped")]
            await f.automation.evaluate()
            f.automation.stopCurrentMeetings()
            await f.automation.evaluate()
            let stoppedOperations = f.store.operations
            f.automation.setPreset(f.preset.id)
            for _ in 0..<3 { await f.automation.evaluate() }
            try check(f.automation.presetID == f.preset.id && !f.automation.hasPendingRestoration,
                      "Stopped preset setting must update without creating restoration")
            try check(f.store.operations == stoppedOperations && f.store.bulb.brightness == 61,
                      "Changing preset must not resume a stopped meeting or change the light")
            f.meetings.events.append(f.meetings.current("new-after-setting"))
            await f.automation.evaluate()
            try check(Array(f.store.operations.suffix(2)) == [.capture("test-bulb"), .apply("test-bulb", f.preset)],
                      "Next eligible meeting must use newly selected preset")
        }

        try await run("capture failure never applies or retries automatically") { f in
            f.store.captureFailures = 1
            await f.activate()
            try check(f.store.operations == [.capture("test-bulb")], "Failed capture must prevent apply")
            try check(f.automation.error != nil && !f.automation.hasPendingRestoration,
                      "Capture failure must publish error without restoration")
            for _ in 0..<3 { await f.automation.evaluate() }
            try check(f.store.operations.count == 1, "Polling must not retry failed capture")
            f.automation.retry()
            await f.automation.evaluate()
            try check(f.store.operations == [.capture("test-bulb"), .capture("test-bulb"), .apply("test-bulb", f.preset)],
                      "Explicit retry must recapture then apply")
            try check(f.automation.error == nil, "Successful retry must clear error")
        }

        try await run("apply failure retains capture; explicit retry does not recapture") { f in
            let original = f.store.bulb
            f.store.applyFailures = 1
            await f.activate()
            try check(f.automation.error != nil && f.automation.hasPendingRestoration,
                      "Failed apply must retain original restoration")
            try check(f.store.bulb.brightness == original.brightness, "Injected failure must not mutate bulb")
            await f.automation.evaluate()
            try check(f.store.operations.count == 2, "Failed apply must not automatically retry")
            f.automation.retry()
            await f.automation.evaluate()
            try check(f.store.operations == [.capture("test-bulb"), .apply("test-bulb", f.preset), .apply("test-bulb", f.preset)],
                      "Retry must reuse original capture")
            try check(f.automation.error == nil, "Successful apply retry clears error")
            f.meetings.events = []
            await f.automation.evaluate()
            guard case let .apply(_, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected original restoration after retry")
            }
            try check(sameValues(restored, original), "Retry must preserve original restoration values")
        }

        for failure in ["Calendar read access is required. Grant access, then Retry.",
                        "The selected calendars are unavailable. Choose calendars, then Retry."] {
            try await run("provider error preserves restoration until explicit Retry: \(failure)") { f in
                let original = f.store.bulb
                await f.activate()
                let savedBefore = try f.savedSettings()
                let restorationBefore = savedBefore["restoration"] as? NSDictionary
                f.meetings.failure = failure
                await f.automation.evaluate()
                let failedReads = f.meetings.reads
                try check(f.automation.error == failure && f.automation.hasPendingRestoration,
                          "Permission/calendar provider failure must retain pending restoration")
                // Recover the source and let the event end, but do not explicitly Retry yet.
                f.meetings.failure = nil
                f.meetings.events = []
                for _ in 0..<3 { await f.automation.evaluate() }
                let savedAfter = try f.savedSettings()
                try check(f.meetings.reads == failedReads && f.store.operations.count == 2,
                          "Polling must neither reread failed provider nor restore implicitly")
                try check(f.automation.error == failure && f.automation.hasPendingRestoration &&
                          restorationBefore == savedAfter["restoration"] as? NSDictionary,
                          "Provider failure must preserve error and persisted original capture until Retry")
                f.automation.retry()
                await f.automation.evaluate()
                guard case let .apply(host, restored) = f.store.operations.last else {
                    throw AppFailure(message: "Expected restoration after provider Retry")
                }
                try check(f.meetings.reads > failedReads && f.store.operations.count == 3 &&
                          host == "test-bulb" && sameValues(restored, original),
                          "Explicit Retry must reread provider and restore original state")
                try check(f.automation.error == nil && !f.automation.hasPendingRestoration,
                          "Successful provider Retry must clear error and restoration")
            }
        }

        try await run("restoration failure is not retried by polls; manual Retry restores original") { f in
            let original = f.store.bulb
            await f.activate()
            let savedBefore = try f.savedSettings()
            let restorationBefore = savedBefore["restoration"] as? NSDictionary
            f.store.applyFailures = 1
            f.meetings.events = []
            await f.automation.evaluate()
            guard case let .apply(host, attempted) = f.store.operations.last else {
                throw AppFailure(message: "Expected failed restoration attempt")
            }
            try check(f.store.operations.count == 3 && host == "test-bulb" && sameValues(attempted, original),
                      "Restoration must attempt original values on original host")
            try check(f.automation.error?.contains("Could not restore the bulb") == true &&
                      f.automation.hasPendingRestoration && f.store.bulb.brightness == 85,
                      "Failed restore must publish error, retain capture, and leave bulb unchanged")
            for _ in 0..<3 { await f.automation.evaluate() }
            let savedAfter = try f.savedSettings()
            try check(f.store.operations.count == 3 && f.automation.error != nil &&
                      restorationBefore == savedAfter["restoration"] as? NSDictionary,
                      "Polls must not retry failed restoration or discard persisted capture")
            f.automation.retry()
            await f.automation.evaluate()
            try check(f.store.operations.count == 4 && f.store.operations[3] == f.store.operations[2],
                      "Manual Retry must repeat only restoration, without recapturing")
            try check(f.automation.error == nil && !f.automation.hasPendingRestoration &&
                      sameValues(attempted, f.store.bulb),
                      "Successful restoration Retry must restore original values and clear error")
            let saved = try f.savedSettings()
            try check(saved["restoration"] == nil, "Successful Retry must clear persisted restoration")
            await f.automation.evaluate()
            try check(f.store.operations.count == 4, "Successful Retry must not restore again on poll")
        }

        try await run("disable restores while meeting remains active") { f in
            let original = f.store.bulb
            await f.activate()
            f.automation.setEnabled(false)
            await f.automation.evaluate()
            guard case let .apply(_, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected restore on disable")
            }
            try check(f.store.operations.count == 3 && sameValues(restored, original), "Disable restores once")
            try check(!f.automation.enabled && !f.automation.hasPendingRestoration, "Disable clears saved state")
            await f.automation.evaluate()
            try check(f.store.operations.count == 3, "Disabled polling must not reapply")
        }

        try await run("shutdown restores once and prevents future work") { f in
            let original = f.store.bulb
            await f.activate()
            await f.automation.shutdown()
            guard case let .apply(_, restored) = f.store.operations.last else {
                throw AppFailure(message: "Expected restore on shutdown")
            }
            try check(f.store.operations.count == 3 && sameValues(restored, original), "Shutdown restores original")
            try check(!f.automation.hasPendingRestoration, "Shutdown clears restoration")
            f.automation.retry()
            f.automation.setEnabled(true)
            await f.automation.evaluate()
            await f.automation.shutdown()
            try check(f.store.operations.count == 3, "Shutdown is terminal and idempotent")
        }

        try await run("isolated raw settings load without live Calendar access", rawSettings: [
            "enabled": false, "calendars": ["seed-calendar"], "suppressed": [:]
        ]) { f in
            try check(!f.automation.enabled && f.automation.calendarIDs == ["seed-calendar"], "Load isolated JSON seed")
            await f.automation.evaluate()
            try check(f.store.operations.isEmpty, "Disabled seeded configuration must not access bulb")
        }
        print("Calendar automation lifecycle tests passed")
    }
}
