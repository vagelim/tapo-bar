import AppKit
import SwiftUI
import Security
import Combine

struct Bulb: Decodable, Identifiable {
    var id: String { host }
    let host: String
    let alias: String
    let model: String
    let isOn: Bool
    let brightness: Int?
    let temperature: Int?
    let hue: Int?
    let saturation: Int?
    let minTemperature: Int?
    let maxTemperature: Int?
}

struct Reply: Decodable {
    let ok: Bool
    let error: String?
    let devices: [Bulb]?
    let device: Bulb?
}

struct Credentials: Codable {
    var username: String
    var password: String
}

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum CredentialStore {
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.TapoBar",
         kSecAttrAccount as String: "tapo-credentials"]
    }

    static func load() throws -> Credentials? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw AppFailure(message: "Could not read credentials from Keychain (\(status)).")
        }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }

    static func save(_ credentials: Credentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var request = query
            request[kSecValueData as String] = data
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let inserted = SecItemAdd(request as CFDictionary, nil)
            guard inserted == errSecSuccess else {
                throw AppFailure(message: "Could not save credentials in Keychain (\(inserted)).")
            }
        } else if status != errSecSuccess {
            throw AppFailure(message: "Could not update credentials in Keychain (\(status)).")
        }
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppFailure(message: "Could not remove credentials from Keychain (\(status)).")
        }
    }
}

enum Bridge {
    static func run(_ request: [String: Any]) async throws -> Reply {
        let data = try JSONSerialization.data(withJSONObject: request)
        let resources = Bundle.main.resourceURL!
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = resources.appendingPathComponent("runtime/bin/python")
            process.arguments = [resources.appendingPathComponent("bulb.py").path]
            var environment = ProcessInfo.processInfo.environment
            environment["PYTHONDONTWRITEBYTECODE"] = "1"
            environment["PYTHONUNBUFFERED"] = "1"
            process.environment = environment
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
            let response = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw AppFailure(message: "The local bulb helper stopped unexpectedly. Try connecting again.")
            }
            guard let reply = try? JSONDecoder().decode(Reply.self, from: response) else {
                throw AppFailure(message: "The local bulb helper returned an invalid response.")
            }
            return reply
        }.value
    }
}

@MainActor
final class BulbStore: ObservableObject {
    @Published var presets: [LightPreset] = []
    @Published var presetName = ""
    @Published var devices: [Bulb] = []
    @Published var selectedHost = UserDefaults.standard.string(forKey: "selectedHost") ?? ""
    @Published var username = ""
    @Published var password = ""
    @Published var manualHost = ""
    @Published var settings = true
    @Published var busy = false
    @Published var error: String?
    @Published var brightness = 100.0
    @Published var temperature = 2700.0
    @Published var hue = 0.0
    @Published var saturation = 100.0
    private var credentials: Credentials?
    var bulb: Bulb? { devices.first { $0.host == selectedHost } }

    init() {
        if let data = UserDefaults.standard.data(forKey: "lightPresets"),
           let saved = try? JSONDecoder().decode([LightPreset].self, from: data) {
            presets = saved
        }
        do {
            credentials = try CredentialStore.load()
            username = credentials?.username ?? ""
            settings = credentials == nil
            if credentials != nil {
                Task { await request(selectedHost.isEmpty ? "discover" : "state") }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func connect() async {
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !password.isEmpty else {
            error = "Enter your Tapo account email and password."
            return
        }
        let updated = Credentials(username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
        await request("discover", host: manualHost.trimmingCharacters(in: .whitespacesAndNewlines), candidate: updated)
        if error == nil, bulb != nil {
            password = ""
            settings = false
        }
    }

    func reconnect() async {
        await request("discover", host: manualHost.trimmingCharacters(in: .whitespacesAndNewlines))
        if error == nil, bulb != nil { settings = false }
    }

    func forget() {
        do {
            try CredentialStore.delete()
            credentials = nil
            password = ""
            username = ""
            devices = []
            selectedHost = ""
            UserDefaults.standard.removeObject(forKey: "selectedHost")
            settings = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func saveCurrentPreset() async {
        guard !busy else { return }
        let name = String(presetName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !name.isEmpty else { error = "Enter a name for this preset."; return }
        await request("state")
        guard error == nil, let bulb else { return }
        presets.append(LightPreset(name: name, bulb: bulb))
        persistPresets()
        presetName = ""
    }

    func deletePreset(_ id: UUID) {
        presets.removeAll { $0.id == id }
        persistPresets()
    }

    private func persistPresets() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(presets), forKey: "lightPresets")
        } catch {
            self.error = "Could not save presets on this Mac."
        }
    }

    func select(_ host: String) {
        selectedHost = host
        UserDefaults.standard.set(host, forKey: "selectedHost")
        syncControls()
    }

    func syncControls() {
        guard let bulb else { return }
        brightness = Double(bulb.brightness ?? 100)
        temperature = Double(min(max(bulb.temperature ?? 2700, bulb.minTemperature ?? 2500), bulb.maxTemperature ?? 6500))
        hue = Double(bulb.hue ?? 0)
        saturation = Double(bulb.saturation ?? 100)
    }

    @discardableResult
    func request(_ action: String, values: [String: Any] = [:], host: String? = nil, candidate: Credentials? = nil) async -> Bool {
        guard !busy else { return false }
        guard let credentials = candidate ?? credentials else { settings = true; return false }
        busy = true
        error = nil
        defer { busy = false }
        var request: [String: Any] = ["action": action, "username": credentials.username, "password": credentials.password]
        let address = host ?? (action == "discover" ? "" : selectedHost)
        if !address.isEmpty { request["host"] = address }
        request.merge(values) { _, new in new }
        do {
            let reply = try await Bridge.run(request)
            guard reply.ok else { throw AppFailure(message: reply.error ?? "Unable to reach the bulb.") }
            if let discovered = reply.devices {
                guard !discovered.isEmpty else {
                    throw AppFailure(message: "No compatible bulbs found. Check that the bulb and Mac are on the same local network, or enter the bulb’s IP address.")
                }
                if let candidate {
                    try CredentialStore.save(candidate)
                    self.credentials = candidate
                }
                devices = discovered.sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
                if !devices.contains(where: { $0.host == selectedHost }) {
                    select(devices.first?.host ?? "")
                }
            }
            if let updated = reply.device {
                devices.removeAll { $0.host == updated.host }
                devices.append(updated)
            }
            syncControls()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func automationState(host: String) async throws -> Bulb {
        while busy { try await Task.sleep(nanoseconds: 100_000_000) }
        guard await request("state", host: host), let bulb = devices.first(where: { $0.host == host }) else {
            throw AppFailure(message: error ?? "Bulb control is busy or unavailable. Retry when connected.")
        }
        return bulb
    }

    func automationApply(_ preset: LightPreset, host: String) async throws {
        while busy { try await Task.sleep(nanoseconds: 100_000_000) }
        guard await request("preset", values: preset.values, host: host) else {
            throw AppFailure(message: error ?? "Bulb control is busy or unavailable. Retry when connected.")
        }
    }
}

struct LightPreset: Codable, Identifiable {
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

struct MenuView: View {
    @ObservedObject var store: BulbStore
    @ObservedObject var automation: CalendarAutomation

    var body: some View {
        ScrollView {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "lightbulb.fill").foregroundStyle(.yellow)
                Text("Tapo Bar").font(.headline)
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                Button { store.settings.toggle() } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Connection settings")
            }
            if let error = store.error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if store.settings {
                setup
            } else if let bulb = store.bulb {
                controls(bulb)
            } else {
                Text("Connect to your bulb to get started.").foregroundStyle(.secondary)
                Button("Connection settings") { store.settings = true }
            }
            Divider()
            CalendarAutomationView(automation: automation, store: store)
            Divider()
            HStack {
                Text(store.busy ? "Connecting locally…" : "Local Wi-Fi control").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }.buttonStyle(.borderless)
            }
        }
        .padding(20)
        }
        .frame(width: 380, height: 740)
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                if !store.settings, store.bulb != nil, !store.busy { await store.request("state") }
            }
        }
    }

    var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect your Tapo bulb").font(.title3.weight(.semibold))
            Text("Use the Tapo account that owns the bulb. Credentials are saved in macOS Keychain and used to authenticate directly with the bulb.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Tapo email", text: $store.username)
                .textContentType(.username)
            SecureField("Tapo password", text: $store.password)
                .textContentType(.password)
            TextField("Bulb IP address (optional)", text: $store.manualHost)
            HStack {
                Button("Save & connect") { Task { await store.connect() } }
                    .buttonStyle(.borderedProminent)
                Button("Discover") { Task { await store.reconnect() } }
            }
            Text("Already saved credentials? Use Discover without re-entering your password. If authentication fails, check Tapo → Tapo Lab → Third-Party Compatibility.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Forget saved credentials", role: .destructive) { store.forget() }
                .buttonStyle(.borderless)
                .disabled(automation.enabled || automation.hasPendingRestoration || automation.working)
        }
        .textFieldStyle(.roundedBorder)
        .disabled(store.busy)
    }

    func controls(_ bulb: Bulb) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if store.devices.count > 1 {
                Picker("Bulb", selection: Binding(get: { store.selectedHost }, set: { store.select($0) })) {
                    ForEach(store.devices) { device in Text(device.alias).tag(device.host) }
                }
                .disabled(automation.hasPendingRestoration || automation.working)
            }
            HStack {
                VStack(alignment: .leading) {
                    Text(bulb.alias).font(.title3.weight(.semibold))
                    Text("\(bulb.model) · \(bulb.host)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Power", isOn: Binding(get: { bulb.isOn }, set: { value in
                    Task { await store.request("power", values: ["value": value]) }
                })).labelsHidden().toggleStyle(.switch)
            }
            if bulb.brightness != nil {
                slider("Brightness", value: $store.brightness, range: 1...100, suffix: "%") {
                    await store.request("brightness", values: ["value": Int(store.brightness)])
                }
            }
            if let minimum = bulb.minTemperature, let maximum = bulb.maxTemperature, minimum < maximum {
                slider("White temperature", value: $store.temperature, range: Double(minimum)...Double(maximum), suffix: " K") {
                    await store.request("temperature", values: ["value": Int(store.temperature)])
                }
                HStack {
                    ForEach([("Warm", 2700), ("Neutral", 4000), ("Cool", 6500)], id: \.0) { name, kelvin in
                        Button(name) { Task { await store.request("temperature", values: ["value": min(max(kelvin, minimum), maximum)]) } }
                    }
                }
            }
            if bulb.hue != nil {
                slider("Color hue", value: $store.hue, range: 0...360, suffix: "°") { await sendColor() }
                slider("Saturation", value: $store.saturation, range: 0...100, suffix: "%") { await sendColor() }
                HStack(spacing: 14) {
                    ForEach([0, 30, 60, 120, 180, 240, 280, 330], id: \.self) { hue in
                        Button {
                            Task { await store.request("color", values: ["hue": hue, "saturation": 100]) }
                        } label: {
                            Circle().fill(Color(hue: Double(hue) / 360, saturation: 1, brightness: 1)).frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help("Hue \(hue)°")
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Presets").font(.callout.weight(.semibold))
                HStack {
                    TextField("Preset name", text: $store.presetName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await store.saveCurrentPreset() } }
                    Button("Save current") { Task { await store.saveCurrentPreset() } }
                        .disabled(store.presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !store.presets.isEmpty {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(store.presets) { preset in
                                HStack {
                                    Button(preset.name) {
                                        Task { await store.request("preset", values: preset.values) }
                                    }
                                    .buttonStyle(.bordered)
                                    Spacer()
                                    Button(role: .destructive) { store.deletePreset(preset.id) } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Delete preset")
                                    .disabled(automation.protectsPreset(preset.id))
                                }
                            }
                        }
                    }
                    .frame(height: min(CGFloat(store.presets.count) * 32, 110))
                }
            }
            Button("Refresh status") { Task { await store.request("state") } }
                .buttonStyle(.borderless)
        }
        .disabled(store.busy)
    }

    func sendColor() async {
        await store.request("color", values: ["hue": Int(store.hue), "saturation": Int(store.saturation)])
    }

    func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, suffix: String, apply: @escaping () async -> Void) -> some View {
        VStack(spacing: 5) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text("\(Int(value.wrappedValue))\(suffix)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 1) { editing in
                if !editing { Task { await apply() } }
            }
        }
    }
}

@MainActor
final class StatusBarController: NSObject, NSApplicationDelegate {
    private let store = BulbStore()
    private lazy var automation = CalendarAutomation(store: store)
    private var terminating = false
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var observation: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Tapo Bar — click for controls, right-click for presets"
        }
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: MenuView(store: store, automation: automation))
        automation.start()
        observation = store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateIcon() }
        }
        updateIcon()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        Task {
            while store.busy { try? await Task.sleep(nanoseconds: 100_000_000) }
            await automation.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func updateIcon() {
        let name = store.bulb?.isOn == true ? "lightbulb.fill" : "lightbulb"
        statusItem?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Tapo Bar")
    }

    @objc private func handleClick() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            popover.performClose(nil)
            showPresetMenu()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showControls()
        }
    }

    @objc private func showControls() {
        guard let button = statusItem.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showPresetMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let heading = NSMenuItem(title: store.bulb?.alias ?? "Tapo Bar", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        menu.addItem(.separator())
        if store.presets.isEmpty {
            let empty = NSMenuItem(title: "No saved presets", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for preset in store.presets {
                let item = NSMenuItem(title: preset.name, action: #selector(applyPreset(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = preset.id
                item.isEnabled = !store.busy && !store.selectedHost.isEmpty
                menu.addItem(item)
            }
        }
        if store.busy {
            let busy = NSMenuItem(title: "Connecting locally…", action: nil, keyEquivalent: "")
            busy.isEnabled = false
            menu.addItem(busy)
        }
        menu.addItem(.separator())
        let controls = NSMenuItem(title: "Open controls…", action: #selector(showControls), keyEquivalent: "")
        controls.target = self
        menu.addItem(controls)
        let quit = NSMenuItem(title: "Quit Tapo Bar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
    }

    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let preset = store.presets.first(where: { $0.id == id }), !store.busy else { return }
        Task {
            await store.request("preset", values: preset.values)
            if store.error != nil { showControls() }
        }
    }
}

@main
struct TapoBarApp: App {
    @NSApplicationDelegateAdaptor(StatusBarController.self) private var controller

    var body: some Scene {
        Settings { EmptyView() }
    }
}
