// The downloadable "Mac Remote" menu bar app: the agent in macremoted.swift plus a setup window,
// so nobody needs Terminal. Built by build-app.sh with -D STANDALONE; install.sh doesn't use this file.

import AppKit
import AVFoundation
import CoreImage.CIFilterBuiltins
import Security
import ServiceManagement
import SwiftUI

// MARK: - Tailscale

struct TailscaleDevice: Identifiable, Equatable {
    let id: String  // IPv4
    let name: String
    let online: Bool
}

enum TailscaleState: Equatable {
    case checking, notInstalled, notRunning
    case running(ip: String, ipv6: String?, phones: [TailscaleDevice])
}

enum TailscaleCLI {
    static var path: String? {
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Reads `tailscale status`. Runs off the main thread.
    static func state() async -> TailscaleState {
        guard let path else { return .notInstalled }
        return await Task.detached { () -> TailscaleState in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["status", "--json"]
            // Tells the Tailscale app's binary to act as the command line tool.
            process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return .notRunning }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { if process.isRunning { process.terminate() } }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return parse(data)
        }.value
    }

    static func parse(_ data: Data) -> TailscaleState {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["BackendState"] as? String == "Running",
              let addresses = (json["Self"] as? [String: Any])?["TailscaleIPs"] as? [String],
              let ip = addresses.first(where: { !$0.contains(":") })
        else { return .notRunning }
        let phones = ((json["Peer"] as? [String: [String: Any]])?.values).map(Array.init) ?? []
        let devices = phones.compactMap { peer -> TailscaleDevice? in
            guard peer["OS"] as? String == "iOS",  // iPhone and iPad
                  let ip = (peer["TailscaleIPs"] as? [String])?.first(where: { !$0.contains(":") }) else { return nil }
            let dnsName = (peer["DNSName"] as? String)?.split(separator: ".").first.map(String.init)
            return TailscaleDevice(id: ip, name: dnsName ?? peer["HostName"] as? String ?? ip, online: peer["Online"] as? Bool ?? false)
        }
        return .running(ip: ip, ipv6: addresses.first { $0.contains(":") },
                        phones: devices.sorted { ($0.online ? 0 : 1, $0.name) < ($1.online ? 0 : 1, $1.name) })
    }
}

// MARK: - Settings on disk

enum AgentFiles {
    static var tokenURL: URL { supportDir.appendingPathComponent("token") }
    static var configURL: URL { supportDir.appendingPathComponent("config.json") }

    /// Creates the private folder and a random token the first time.
    static func prepare() throws {
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
        if let size = try? FileManager.default.attributesOfItem(atPath: tokenURL.path)[.size] as? Int, size >= 32 { return }
        try newToken()
    }

    static func newToken() throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw AgentError("Couldn't create a token.") }
        try write(Data(bytes.map { String(format: "%02x", $0) }.joined().utf8), to: tokenURL)
    }

    static func save(ip: String, ipv6: String?, phones: [String]) throws {
        var config: [String: Any] = ["bindAddresses": ["127.0.0.1", ip], "allowedPeers": ["127.0.0.1"] + phones.sorted(),
                                     "port": Int(listenPort)]
        if let ipv6 { config["tailnetIPv6"] = ipv6 }
        try write(JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]), to: configURL)
    }

    private static func write(_ data: Data, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw AgentError("Couldn't save \(url.lastPathComponent).") }
    }
}

// MARK: - Setup model

@MainActor
final class SetupModel: ObservableObject {
    @Published private(set) var tailscale = TailscaleState.checking
    @Published private(set) var phones: Set<String>
    @Published private(set) var granted: [String: Bool] = [:]
    @Published private(set) var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var showsCode = false
    @Published var problem: String?
    private let server: Server

    init(server: Server) {
        self.server = server
        phones = Set(server.config.allowedPeers).subtracting(["127.0.0.1"])
    }

    var isReady: Bool {
        if case .running = tailscale { return !phones.isEmpty }
        return false
    }

    func refresh() async {
        tailscale = await TailscaleCLI.state()
        // This Mac's address can change if it's removed from Tailscale and added again.
        if case .running(let ip, _, _) = tailscale, !phones.isEmpty, !server.config.bindAddresses.contains(ip) { save() }
        refreshPermissions()
    }

    func refreshPermissions() {
        let now = permissions()
        granted = ["accessibility": now["accessibility"] as? Bool ?? false, "screen": now["screen"] as? Bool ?? false,
                   "camera": now["camera"] as? String == "granted", "location": now["location"] as? String == "granted"]
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setPhone(_ phone: TailscaleDevice, allowed: Bool) {
        if allowed { phones.insert(phone.id) } else { phones.remove(phone.id) }
        showsCode = false
        save()
    }

    private func save() {
        guard case .running(let ip, let ipv6, _) = tailscale else { return }
        do {
            try AgentFiles.save(ip: ip, ipv6: ipv6, phones: Array(phones))
            server.apply(loadConfig())
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { problem = "Couldn't change Open at Login: \(error.localizedDescription)" }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    var pairingLink: String? {
        guard case .running(let ip, _, _) = tailscale else { return nil }
        var parts = URLComponents()
        parts.scheme = "macremote"
        parts.host = "add"
        parts.queryItems = [URLQueryItem(name: "name", value: Host.current().localizedName ?? "Mac"), URLQueryItem(name: "host", value: ip),
                            URLQueryItem(name: "port", value: String(listenPort)), URLQueryItem(name: "token", value: server.token)]
        return parts.string
    }

    func request(_ permission: SetupPermission) {
        // Only the first request shows Apple's prompt. After that, the switch is in System Settings.
        let asked = "asked.\(permission.id)"
        if UserDefaults.standard.bool(forKey: asked) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.pane)")!)
            return
        }
        UserDefaults.standard.set(true, forKey: asked)
        switch permission.id {
        case "accessibility": _ = CGRequestPostEventAccess()
        case "screen": _ = CGRequestScreenCaptureAccess()
        case "camera": AVCaptureDevice.requestAccess(for: .video) { _ in Task { @MainActor in self.refreshPermissions() } }
        default: location.request()
        }
    }
}

struct SetupPermission: Identifiable {
    let id: String
    let title: String
    let reason: String
    let symbol: String
    let pane: String

    static let all = [
        SetupPermission(id: "accessibility", title: "Accessibility", reason: "Mouse, keyboard and media keys", symbol: "accessibility", pane: "Privacy_Accessibility"),
        SetupPermission(id: "screen", title: "Screen Recording", reason: "See this Mac's screen on your iPhone", symbol: "rectangle.inset.filled.badge.record", pane: "Privacy_ScreenCapture"),
        SetupPermission(id: "camera", title: "Camera", reason: "Optional: webcam and alert photos", symbol: "web.camera", pane: "Privacy_Camera"),
        SetupPermission(id: "location", title: "Location", reason: "Optional: show the Wi-Fi network name", symbol: "location", pane: "Privacy_LocationServices"),
    ]
}

// MARK: - Setup window

struct SetupView: View {
    @ObservedObject var model: SetupModel

    var body: some View {
        Form {
            Section {
                switch model.tailscale {
                case .checking:
                    HStack { ProgressView().controlSize(.small); Text("Looking for Tailscale…") }
                case .notInstalled:
                    row("Tailscale isn't installed", "It's free, and connects your iPhone to this Mac privately from anywhere.", done: false) {
                        Link("Get Tailscale", destination: URL(string: "https://tailscale.com/download/mac")!)
                    }
                case .notRunning:
                    row("Tailscale isn't connected", "Open it and sign in.", done: false) {
                        Button("Open Tailscale") {
                            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Tailscale.app"), configuration: .init())
                        }
                    }
                case .running(let ip, _, _):
                    row("Connected", ip, done: true) { EmptyView() }
                }
            } header: { header(1, "Tailscale") }

            if case .running(_, _, let phones) = model.tailscale {
                Section {
                    if phones.isEmpty {
                        row("No iPhone found", "Install Tailscale on your iPhone and sign in with the same account.", done: false) {
                            Link("Get it", destination: URL(string: "https://tailscale.com/download/ios")!)
                        }
                    }
                    ForEach(phones) { phone in
                        Toggle(isOn: Binding(get: { model.phones.contains(phone.id) }, set: { model.setPhone(phone, allowed: $0) })) {
                            Text(phone.name)
                            Text(phone.online ? "Online" : "Offline").foregroundStyle(.secondary)
                        }
                    }
                } header: { header(2, "Choose your iPhone") } footer: {
                    Text("Only the devices you turn on can control this Mac.").foregroundStyle(.secondary)
                }
            }

            Section {
                ForEach(SetupPermission.all) { permission in
                    row(permission.title, permission.reason, symbol: permission.symbol, done: model.granted[permission.id] == true) {
                        Button("Allow…") { model.request(permission) }
                    }
                }
                if model.granted["screen"] == false, UserDefaults.standard.bool(forKey: "asked.screen") {
                    HStack {
                        Text("Already allowed Screen Recording? It starts working after a restart of this app.").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Restart App") { MacAppDelegate.relaunch() }
                    }
                }
            } header: { header(3, "Permissions") }

            Section {
                row("Add this Mac to your iPhone", model.isReady ? "Shows a code to scan." : "Finish steps 1 and 2 first.", symbol: "qrcode", done: false) {
                    Button("Show Code") { model.showsCode = true }.buttonStyle(.borderedProminent).disabled(!model.isReady)
                }
            } header: { header(4, "Connect") }

            Section {
                Toggle("Open at Login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
                if let problem = model.problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
        .disabled(model.showsCode)
        .frame(width: 500, height: 680)
        // An overlay, not a sheet: a sheet is its own window and would show up in screen sharing.
        .overlay { if model.showsCode, let link = model.pairingLink { codeCard(link) } }
        .task {
            // Permissions and Tailscale change outside this window, so keep looking while it's open.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onDisappear { model.showsCode = false }
    }

    private func codeCard(_ link: String) -> some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.45)).onTapGesture { model.showsCode = false }
            VStack(spacing: 12) {
                Text("Add this Mac to your iPhone").font(.headline)
                if let code = Self.qrCode(link) {
                    Image(nsImage: code).interpolation(.none).resizable().frame(width: 250, height: 250)
                        .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Pairing code")
                }
                Text("In Mac Remote on your iPhone, tap Add, then Scan code.").font(.callout)
                Text("Keep this private. Anyone with it who can reach this Mac could control it.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Done") { model.showsCode = false }.keyboardShortcut(.defaultAction)
            }
            .padding(22)
            .frame(width: 350)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private func header(_ number: Int, _ title: String) -> some View { Text("\(number). \(title)") }

    private func row(_ title: String, _ detail: String, symbol: String? = nil, done: Bool, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 10) {
            if let symbol { Image(systemName: symbol).frame(width: 22).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done") } else { action() }
        }
    }

    static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}

// MARK: - App

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var model: SetupModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let path = Bundle.main.bundlePath
        if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
            stop("Move Mac Remote to Applications first", "Drag it into your Applications folder, then open it from there.")
        }
        Task {
            if await Self.anotherAgentIsRunning() {
                stop("Mac Remote is already running",
                     "Another copy is using this Mac's port. If you installed the agent from Terminal, remove it with mac-agent/uninstall.sh first.")
            }
            do { try AgentFiles.prepare() } catch { stop("Mac Remote couldn't start", error.localizedDescription) }
            startAgent()
        }
    }

    private func startAgent() {
        let server = Server(token: loadToken(), config: loadConfig())
        startServices(server)
        let model = SetupModel(server: server)
        self.model = model

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "laptopcomputer.and.iphone", accessibilityDescription: "Mac Remote")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item

        Task {
            await model.refresh()
            if !model.isReady || model.granted["accessibility"] != true || model.granted["screen"] != true { showSetup() }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = menu.addItem(withTitle: model?.isReady == true ? "Ready for your iPhone" : "Setup isn't finished", action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showSetup), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Add to an iPhone…", action: #selector(showCode), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mac Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        Task { await model?.refresh() }
    }

    @objc private func showCode() {
        showSetup()
        if model?.isReady == true { model?.showsCode = true }
    }

    @objc private func showSetup() {
        guard let model else { return }
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SetupView(model: model)))
            window.title = "Mac Remote"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            // The code must not show up in screenshots or screen sharing (except in a test copy).
            if ProcessInfo.processInfo.environment["MACREMOTE_SUPPORT_DIR"] == nil { window.sharingType = .none }
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model?.showsCode = false
        window = nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSetup()
        return false
    }

    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.environment = ["MACREMOTE_RELAUNCH": "1"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private static func anotherAgentIsRunning() async -> Bool {
        // After "Restart App", give the old copy a moment to let go of the port.
        let attempts = ProcessInfo.processInfo.environment["MACREMOTE_RELAUNCH"] == nil ? 1 : 10
        for attempt in 1...attempts {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(listenPort)/health")!)
            request.timeoutInterval = 2
            if (try? await URLSession.shared.data(for: request)) == nil { return false }
            if attempt < attempts { try? await Task.sleep(for: .milliseconds(500)) }
        }
        return true
    }

    private func stop(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Quit")
        NSApp.activate()
        alert.runModal()
        exit(1)
    }
}

@MainActor
func runMacApp() -> Never {
    let app = NSApplication.shared
    let delegate = MacAppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
    exit(0)
}
