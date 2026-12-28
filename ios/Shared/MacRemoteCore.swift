import Foundation
import LocalAuthentication
import UIKit
import WidgetKit
import UniformTypeIdentifiers

struct MacRemoteProfile: Codable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
    let baseURL: URL
    let token: String

    var host: String { baseURL.host() ?? "?" }

    /// Stands in when no computer has been added yet. Requests for it fail without touching the network.
    static let none = MacRemoteProfile(id: "none", name: "No computer", baseURL: URL(string: "http://127.0.0.1")!, token: "")
}

struct MacStatus: Codable, Equatable {
    struct Battery: Codable, Equatable {
        var percent: Int
        var charging: Bool
        var charged: Bool
        var onAC: Bool
        var minutesRemaining: Int?
    }

    struct Permissions: Codable, Equatable {
        var camera: String?
        var screen: Bool?
        var accessibility: Bool?
        var location: String?
    }

    var platform: String?
    var desktop: String?
    var isLinux: Bool { platform == "linux" }
    var desktopDescription: String {
        switch desktop {
        case "virtual": "Virtual desktop"
        case "x11": "X11 desktop"
        default: "Headless"
        }
    }
    var name: String
    var battery: Battery?
    var volume: Int?
    var muted: Bool
    /// Built-in display brightness 0-100; nil when the Mac can't report it.
    var brightness: Int?
    var locked: Bool
    var timestamp: Date
    var idleSeconds: Int?
    var frontApp: String?
    var wifi: String?
    var diskFreeBytes: Int64?
    var diskTotalBytes: Int64?
    var keepAwake: Bool?
    var cameraActive: Bool?
    var permissions: Permissions?
    var brightnessWatch: BrightnessWatch?
    var batteryAlerts: Bool?
    /// True when the Mac can push alerts and at least one phone has registered.
    var phoneAlerts: Bool?
    var pushDevices: Int?
    var nowPlaying: NowPlayingInfo?

    struct BrightnessWatch: Codable, Equatable {
        struct Alert: Codable, Equatable {
            var from: Int
            var to: Int
            var at: Date
        }
        var armed: Bool
        var baseline: Int
        var attachPhoto: Bool
        var since: Date?
        var lastAlert: Alert?
        var lockOnChange: Bool?
        var alertCount: Int?
    }

    struct NowPlayingInfo: Codable, Equatable {
        var title: String
        var artist: String?
        var album: String?
        var app: String?
        var playing: Bool?
    }
}

/// A brightness alert recorded on the Mac (GET /alerts/history). Its photo stays on the Mac.
struct AlertEvent: Codable, Hashable, Identifiable {
    var id: String
    var at: Date
    var from: Int
    var to: Int
    var frontApp: String?
    var macWasLocked: Bool
    var lockedByWatch: Bool
    var hasPhoto: Bool
}

/// Full Now Playing info from GET /nowplaying (includes artwork).
struct NowPlayingDetail: Decodable, Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var app: String?
    var playing: Bool?
    var duration: Double?
    var elapsed: Double?
    var artwork: String?

    var artworkData: Data? { artwork.flatMap { Data(base64Encoded: $0) } }
}

enum PowerAction: String, Identifiable {
    case sleep, restart, shutdown
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sleep: "Sleep"
        case .restart: "Restart"
        case .shutdown: "Shut Down"
        }
    }
    var symbol: String {
        switch self {
        case .sleep: "moon.fill"
        case .restart: "arrow.clockwise"
        case .shutdown: "power"
        }
    }
    var warning: String {
        switch self {
        case .sleep: "You can't reach the Mac from your phone until someone wakes it."
        case .restart: "Apps with unsaved work may ask to save first. The remote works again once the Mac is back up and logged in."
        case .shutdown: "Apps with unsaved work may ask to save first. You can't turn the Mac back on from your phone."
        }
    }
}

/// Last known state, cached so widgets can show stale data when the Mac is unreachable.
struct MacSnapshot: Codable, Equatable {
    var status: MacStatus?
    var lastSync: Date?
    var lastAttempt: Date?
    /// Set when the Mac couldn't be reached at all.
    var error: String?
    var errorDetail: String?
    /// Set when the Mac was reachable but refused the last action (e.g. a missing permission).
    var actionError: String?

    var isOnline: Bool { error == nil && status != nil }

    static let preview = MacSnapshot(
        status: MacStatus(
            name: "MacBook Pro",
            battery: .init(percent: 82, charging: true, charged: false, onAC: true, minutesRemaining: 35),
            volume: 50, muted: false, locked: false, timestamp: .now),
        lastSync: .now.addingTimeInterval(-120),
        lastAttempt: .now.addingTimeInterval(-120))
}

/// Actions that return the Mac's status.
enum MacAction: String {
    case lock
    case volumeUp = "volume/up"
    case volumeDown = "volume/down"
    case mute
    case brightnessUp = "brightness/up"
    case brightnessDown = "brightness/down"
    case playPause = "media/playpause"
    case nextTrack = "media/next"
    case previousTrack = "media/previous"
    case batteryAlertsOn = "alerts/battery?on=1"
    case batteryAlertsOff = "alerts/battery?on=0"
    case keepAwakeOn = "keepawake?on=1"
    case keepAwakeOff = "keepawake?on=0"
    case displayOff = "display/off"
    case displayOn = "display/on"
    case playSound = "sound"
    case requestPermissions = "permissions/request"
}

enum MacRemoteError: LocalizedError {
    case message(String)
    case unreachable(String)
    var errorDescription: String? {
        switch self {
        case .message(let text), .unreachable(let text): text
        }
    }
}

enum TinyComputerAuthenticationError: LocalizedError, Equatable {
    case unavailable(String)
    case cancelled
    case lockedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .failed(let message): message
        case .cancelled: "Authentication was cancelled."
        case .lockedOut: "Biometric authentication is locked. Use the device passcode to continue."
        }
    }
}

struct TinyComputerPasskeyHandoff: Equatable, Sendable {
    let title: String
    let message: String
    let suggestedAction: String

    static let unavailable = TinyComputerPasskeyHandoff(
        title: "Passkeys stay on the device",
        message: "Mac Remote cannot forward a WebAuthn passkey ceremony or export passkey credentials to the Mac.",
        suggestedAction: "Use the Mac's Touch ID, a security key, or the browser's nearby-device prompt."
    )
}

enum TinyComputerSecurity {
    static var passkeyHandoff: TinyComputerPasskeyHandoff { .unavailable }

    static func canAuthenticate(allowPasscodeFallback: Bool = true) -> Bool {
        let context = LAContext()
        var error: NSError?
        let policy: LAPolicy = allowPasscodeFallback
            ? .deviceOwnerAuthentication
            : .deviceOwnerAuthenticationWithBiometrics
        return context.canEvaluatePolicy(policy, error: &error)
    }

    static func authenticateForTinyComputer(
        reason: String = "Unlock to control your Mac.",
        allowPasscodeFallback: Bool = true
    ) async throws {
        let context = LAContext()
        context.localizedCancelTitle = "Not Now"
        var error: NSError?
        let policy: LAPolicy = allowPasscodeFallback
            ? .deviceOwnerAuthentication
            : .deviceOwnerAuthenticationWithBiometrics

        guard context.canEvaluatePolicy(policy, error: &error) else {
            throw mapAuthenticationError(error)
        }

        do {
            try await context.evaluatePolicy(policy, localizedReason: reason)
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                throw TinyComputerAuthenticationError.cancelled
            case .biometryLockout:
                throw TinyComputerAuthenticationError.lockedOut
            default:
                throw TinyComputerAuthenticationError.failed(error.localizedDescription)
            }
        } catch {
            throw TinyComputerAuthenticationError.failed(error.localizedDescription)
        }
    }

    private static func mapAuthenticationError(_ error: NSError?) -> TinyComputerAuthenticationError {
        guard let error else {
            return .unavailable("Device authentication is unavailable.")
        }
        if let error = LAError.Code(rawValue: error.code) {
            switch error {
            case .biometryLockout:
                return .lockedOut
            case .userCancel, .appCancel, .systemCancel:
                return .cancelled
            default:
                break
            }
        }
        return .unavailable(error.localizedDescription)
    }
}

@MainActor
final class TinyComputerModeGate {
    private(set) var isUnlocked = false
    private var unlockExpiresAt: Date?
    private let validityDuration: TimeInterval

    init(validityDuration: TimeInterval = 15 * 60) {
        self.validityDuration = max(0, validityDuration)
    }

    func enter() async throws {
        try await TinyComputerSecurity.authenticateForTinyComputer()
        isUnlocked = true
        unlockExpiresAt = Date().addingTimeInterval(validityDuration)
    }

    func leave() {
        isUnlocked = false
        unlockExpiresAt = nil
    }

    @discardableResult
    func refresh() -> Bool {
        guard isUnlocked, let unlockExpiresAt else {
            isUnlocked = false
            return false
        }
        if unlockExpiresAt <= Date() {
            leave()
            return false
        }
        return true
    }

    func requireUnlock() async throws {
        guard !refresh() else { return }
        try await enter()
    }
}

struct MacClipboardChange: Equatable {
    enum Source: Equatable {
        case localToMac
        case macToLocal
    }

    let source: Source
    let text: String
}

struct MacClipboardSnapshot: Equatable {
    let text: String?
    let revision: Int?
    let changed: Bool
    let hasText: Bool
}

@MainActor
final class MacClipboardSession {
    struct Configuration {
        var pollInterval: TimeInterval = 1.25
        var pushLocalChanges = true
        var pullRemoteChanges = true
        var applyRemoteChangesToLocal = false

        var effectivePollInterval: TimeInterval {
            min(max(pollInterval, 0.5), 30)
        }
    }

    var onChange: ((MacClipboardChange) -> Void)?
    private(set) var isRunning = false
    private(set) var lastError: String?

    private let configuration: Configuration
    private var pollTask: Task<Void, Never>?
    private var runGeneration = 0
    private var lastLocalChangeCount = UIPasteboard.general.changeCount
    private var lastLocalText: String?
    private var lastRemoteText: String?
    private var hasRemoteBaseline = false

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.lastLocalText = nil
    }

    deinit {
        pollTask?.cancel()
    }

    func start() {
        guard !isRunning else { return }
        runGeneration += 1
        let generation = runGeneration
        isRunning = true
        lastError = nil
        lastLocalChangeCount = UIPasteboard.general.changeCount
        lastLocalText = nil
        hasRemoteBaseline = false
        pollTask = Task { [weak self] in
            await self?.run(generation: generation)
        }
    }

    func stop() {
        runGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        isRunning = false
    }

    func pushLocalToMac() async throws {
        guard let text = UIPasteboard.general.string else {
            throw MacRemoteError.message("The iPhone clipboard has no text to share.")
        }
        try await MacRemote.setClipboard(text)
        lastLocalChangeCount = UIPasteboard.general.changeCount
        lastLocalText = text
        lastRemoteText = text
        hasRemoteBaseline = true
        lastError = nil
    }

    func pullMacToLocal() async throws {
        let text = try await MacRemote.clipboard()
        MacRemote.setLocalClipboard(text)
        lastLocalChangeCount = UIPasteboard.general.changeCount
        lastLocalText = text
        lastRemoteText = text
        hasRemoteBaseline = true
        lastError = nil
    }

    private func run(generation: Int) async {
        if configuration.pullRemoteChanges {
            do {
                let snapshot = try await MacRemote.clipboardSnapshot()
                lastRemoteText = snapshot.text
                lastRemoteRevision = snapshot.revision
                hasRemoteBaseline = true
                lastError = nil
            } catch {
                lastError = MacRemote.describe(error)
            }
        }

        while !Task.isCancelled, generation == runGeneration {
            await pollOnce()
            do {
                try await Task.sleep(nanoseconds: UInt64(configuration.effectivePollInterval * 1_000_000_000))
            } catch {
                break
            }
        }
        if generation == runGeneration { isRunning = false }
    }

    private func pollOnce() async {
        if configuration.pushLocalChanges {
            let pasteboard = UIPasteboard.general
            let changeCount = pasteboard.changeCount
            if changeCount != lastLocalChangeCount {
                lastLocalChangeCount = changeCount
                let localText = pasteboard.hasStrings ? pasteboard.string : nil
                lastLocalText = localText
                if let localText, localText != lastRemoteText {
                    do {
                        try await MacRemote.setClipboard(localText)
                        lastRemoteText = localText
                        hasRemoteBaseline = true
                        lastError = nil
                        onChange?(MacClipboardChange(source: .localToMac, text: localText))
                    } catch {
                        lastError = MacRemote.describe(error)
                    }
                }
            }
        }

        guard configuration.pullRemoteChanges else { return }
        do {
            let previousRevision = lastRemoteRevision
            let snapshot = try await MacRemote.clipboardSnapshot(since: lastRemoteRevision)
            if let revision = snapshot.revision { lastRemoteRevision = revision }
            guard previousRevision == nil || snapshot.changed else { return }
            guard let remoteText = snapshot.text else {
                lastRemoteText = nil
                hasRemoteBaseline = true
                lastError = nil
                return
            }
            guard hasRemoteBaseline else {
                lastRemoteText = remoteText
                hasRemoteBaseline = true
                lastError = nil
                return
            }
            guard remoteText != lastRemoteText else { return }

            lastRemoteText = remoteText
            if configuration.applyRemoteChangesToLocal {
                MacRemote.setLocalClipboard(remoteText)
                lastLocalChangeCount = UIPasteboard.general.changeCount
                lastLocalText = remoteText
            }
            lastError = nil
            onChange?(MacClipboardChange(source: .macToLocal, text: remoteText))
        } catch {
            lastError = MacRemote.describe(error)
        }
    }

    private var lastRemoteRevision: Int?
}

enum MacRemote {
    private static let defaults = UserDefaults.standard
    private static let snapshotKey = "mac.snapshot.v1"
    private static let selectedProfileKey = "mac.selectedProfile.v1"

    static var selectedProfile: MacRemoteProfile {
        let selectedID = defaults.string(forKey: selectedProfileKey)
        let profiles = ComputerStore.profiles
        return profiles.first(where: { $0.id == selectedID }) ?? profiles.first ?? .none
    }

    static func select(_ profile: MacRemoteProfile) {
        defaults.set(profile.id, forKey: selectedProfileKey)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let streamSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 15 * 60
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static var snapshot: MacSnapshot {
        snapshot(for: selectedProfile)
    }

    static func snapshot(for profile: MacRemoteProfile) -> MacSnapshot {
        guard let data = defaults.data(forKey: snapshotKey + "." + profile.id),
              let snapshot = try? JSONDecoder().decode(MacSnapshot.self, from: data)
        else { return MacSnapshot() }
        return snapshot
    }

    private static func save(_ snapshot: MacSnapshot, for profile: MacRemoteProfile) {
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: snapshotKey + "." + profile.id)
        }
    }

    // MARK: Requests

    static func makeRequest(_ path: String, method: String = "GET", json: [String: Any]? = nil,
                            timeout: TimeInterval = 8, profile: MacRemoteProfile? = nil) -> URLRequest {
        let profile = profile ?? selectedProfile
        var base = profile.baseURL.absoluteString
        #if targetEnvironment(simulator)
        // The simulator runs on this Mac, which the agent only answers on loopback.
        if let override = ProcessInfo.processInfo.environment["MACREMOTE_BASE_URL"] { base = override }
        #endif
        var request = URLRequest(url: URL(string: base + "/" + path)!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(profile.token)", forHTTPHeaderField: "Authorization")
        if let json {
            request.httpBody = try? JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Raw request; throws a readable error (the Mac's own message when it sends one).
    static func fetch(_ path: String, method: String = "GET", json: [String: Any]? = nil,
                      timeout: TimeInterval = 8, profile: MacRemoteProfile? = nil) async throws -> Data {
        guard (profile ?? selectedProfile).id != MacRemoteProfile.none.id else {
            throw MacRemoteError.unreachable("Add a computer in Mac Remote first.")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: makeRequest(path, method: method, json: json, timeout: timeout, profile: profile))
        } catch {
            throw MacRemoteError.unreachable(describe(error))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw MacRemoteError.message(errorMessage(code: code, body: data)) }
        return data
    }

    static func fetchJSON(_ path: String, method: String = "GET", json: [String: Any]? = nil,
                          timeout: TimeInterval = 8) async throws -> [String: Any] {
        let data = try await fetch(path, method: method, json: json, timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MacRemoteError.message("Mac returned invalid JSON.")
        }
        return object
    }

    static func errorMessage(code: Int, body: Data) -> String {
        if let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
           let message = json["error"] as? String, code != 401 {
            return message
        }
        return code == 401 ? "Mac rejected the token." : "Mac returned HTTP \(code)."
    }

    // MARK: Status + actions

    @discardableResult
    static func refresh() async -> MacSnapshot {
        await refresh(for: selectedProfile)
    }

    @discardableResult
    static func refresh(for profile: MacRemoteProfile) async -> MacSnapshot {
        await run(path: "status", method: "GET", profile: profile)
    }

    @discardableResult
    static func perform(_ action: MacAction, on profile: MacRemoteProfile? = nil) async -> MacSnapshot {
        let snapshot = await run(path: action.rawValue, method: "POST", profile: profile)
        WidgetCenter.shared.reloadAllTimelines()
        return snapshot
    }

    @discardableResult
    static func setBrightness(_ level: Int, on profile: MacRemoteProfile? = nil) async -> MacSnapshot {
        let snapshot = await run(path: "brightness/set?level=\(min(max(level, 0), 100))", method: "POST", profile: profile)
        WidgetCenter.shared.reloadAllTimelines()
        return snapshot
    }

    @discardableResult
    static func setVolume(_ level: Int, on profile: MacRemoteProfile? = nil) async -> MacSnapshot {
        let snapshot = await run(path: "volume/set?level=\(min(max(level, 0), 100))", method: "POST", profile: profile)
        WidgetCenter.shared.reloadAllTimelines()
        return snapshot
    }

    static func setBrightnessOrThrow(_ level: Int) async throws -> MacStatus {
        let snapshot = await setBrightness(level)
        if let error = snapshot.error ?? snapshot.actionError { throw MacRemoteError.message(error) }
        guard let status = snapshot.status else { throw MacRemoteError.message("No response from Mac.") }
        return status
    }

    /// For App Intents: performs the action and throws a readable error on failure.
    static func performOrThrow(_ action: MacAction) async throws -> MacStatus {
        let snapshot = await perform(action)
        if let error = snapshot.error ?? snapshot.actionError { throw MacRemoteError.message(error) }
        guard let status = snapshot.status else { throw MacRemoteError.message("No response from Mac.") }
        return status
    }

    /// Arms/disarms the brightness watcher and/or sets whether alerts include a webcam photo.
    /// `restore` with `on: false` also brings the Mac's screens back from dark.
    @discardableResult
    static func setBrightnessWatch(on: Bool? = nil, attachPhoto: Bool? = nil, lockOnChange: Bool? = nil,
                                   level: Int? = nil, restore: Bool = false,
                                   profile: MacRemoteProfile? = nil) async -> MacSnapshot {
        var body: [String: Any] = [:]
        if restore { body["restore"] = true }
        if let level { body["level"] = level }
        if let on { body["on"] = on }
        if let attachPhoto { body["attachPhoto"] = attachPhoto }
        if let lockOnChange { body["lockOnChange"] = lockOnChange }
        let snapshot = await run(path: "brightness/watch", method: "POST", json: body, profile: profile)
        if on != nil { WidgetCenter.shared.reloadAllTimelines() }
        return snapshot
    }

    private static func run(path: String, method: String, json: [String: Any]? = nil,
                            profile: MacRemoteProfile? = nil) async -> MacSnapshot {
        let profile = profile ?? selectedProfile
        var snapshot = self.snapshot(for: profile)
        snapshot.lastAttempt = .now
        do {
            let data = try await fetch(path, method: method, json: json, profile: profile)
            snapshot.status = try decoder.decode(MacStatus.self, from: data)
            snapshot.lastSync = .now
            snapshot.error = nil
            snapshot.errorDetail = nil
            snapshot.actionError = nil
        } catch MacRemoteError.unreachable(let message) {
            snapshot.error = message
        } catch {
            // The Mac answered but refused (permission etc.): it is online, the action failed.
            snapshot.error = nil
            snapshot.actionError = error.localizedDescription
        }
        save(snapshot, for: profile)
        return snapshot
    }

    // MARK: Data endpoints

    static func clipboard() async throws -> String {
        try await clipboardSnapshot().text ?? ""
    }

    static func setClipboard(_ text: String) async throws {
        let response = try await fetchJSON("clipboard", method: "POST", json: ["text": text])
        guard (response["ok"] as? Bool) == true else {
            throw MacRemoteError.message("Mac did not confirm the clipboard write.")
        }
    }

    static func clipboardSnapshot(since revision: Int? = nil) async throws -> MacClipboardSnapshot {
        let path = revision.map { "clipboard?since=\($0)" } ?? "clipboard"
        let response = try await fetchJSON(path)
        let hasText = response["hasText"] as? Bool ?? response["text"] != nil
        return MacClipboardSnapshot(
            text: hasText ? response["text"] as? String : nil,
            revision: (response["revision"] as? NSNumber)?.intValue,
            changed: response["changed"] as? Bool ?? true,
            hasText: hasText)
    }

    @MainActor
    static func localClipboard() -> String? {
        UIPasteboard.general.string
    }

    @MainActor
    static func setLocalClipboard(_ text: String) {
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: true])
    }

    static func open(_ url: URL) async throws {
        _ = try await fetch("open", method: "POST", json: ["url": url.absoluteString])
    }

    static func say(_ text: String) async throws {
        _ = try await fetch("say", method: "POST", json: ["text": text])
    }

    static func shortcuts() async throws -> [String] {
        try await fetchJSON("shortcuts", timeout: 20)["shortcuts"] as? [String] ?? []
    }

    static func runShortcut(_ name: String) async throws -> String {
        try await fetchJSON("shortcuts/run", method: "POST", json: ["name": name], timeout: 30)["output"] as? String ?? ""
    }

    static func nowPlaying(on profile: MacRemoteProfile? = nil) async throws -> NowPlayingDetail {
        try decoder.decode(NowPlayingDetail.self, from: try await fetch("nowplaying", timeout: 10, profile: profile))
    }

    private struct AlertHistory: Decodable { var events: [AlertEvent] }

    static func alertHistory(on profile: MacRemoteProfile) async throws -> [AlertEvent] {
        try decoder.decode(AlertHistory.self, from: try await fetch("alerts/history", timeout: 10, profile: profile)).events
    }

    static func alertPhoto(id: String, on profile: MacRemoteProfile) async throws -> Data {
        try await fetch("alerts/photo?id=\(id)", timeout: 20, profile: profile)
    }

    /// Deletes one alert (and its photo) on the Mac, or all of them when id is nil.
    static func clearAlerts(id: String? = nil, on profile: MacRemoteProfile) async throws {
        _ = try await fetch("alerts/clear", method: "POST", json: id.map { ["id": $0] } ?? [:], profile: profile)
    }

    static func power(_ action: PowerAction, on profile: MacRemoteProfile? = nil) async throws {
        _ = try await fetch("power/\(action.rawValue)", method: "POST", profile: profile)
    }

    static func sendTestAlert() async throws {
        _ = try await fetch("alerts/test", method: "POST", timeout: 30)
    }

    static func screenshot() async throws -> Data {
        try await fetch("screenshot", timeout: 25)
    }

    static func stream() async throws -> URLSession.AsyncBytes {
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await streamSession.bytes(for: makeRequest("remote/stream", timeout: 15 * 60))
        } catch {
            throw MacRemoteError.unreachable(describe(error))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            throw MacRemoteError.message(errorMessage(code: code, body: body))
        }
        return bytes
    }

    static func sendInput(_ payload: [String: Any], timeout: TimeInterval = 2) async throws {
        _ = try await fetch("remote/input", method: "POST", json: payload, timeout: timeout)
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? MacRemoteError { return error.localizedDescription }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .notConnectedToInternet, .networkConnectionLost:
                return "Can't reach Mac. Is Tailscale on and the Mac awake?"
            default:
                return error.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

// MARK: - Display helpers

extension MacStatus.Battery {
    var symbolName: String {
        if charging || onAC { return "battery.100percent.bolt" }
        switch percent {
        case 88...: return "battery.100percent"
        case 63..<88: return "battery.75percent"
        case 38..<63: return "battery.50percent"
        case 13..<38: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    var isLow: Bool { percent <= 20 && !onAC }

    var powerDescription: String {
        let time = minutesRemaining.map { m in m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m" }
        if charging { return time.map { "Charging · \($0) to full" } ?? "Charging" }
        if onAC { return charged ? "Charged · on power" : "On power" }
        return time.map { "On battery · \($0) left" } ?? "On battery"
    }
}

extension MacStatus {
    var volumeSymbol: String {
        guard let volume, !muted, volume > 0 else { return "speaker.slash.fill" }
        return volume < 34 ? "speaker.wave.1.fill" : volume < 67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
    }

    var volumeDescription: String {
        if muted { return "Muted" }
        return volume.map { "\($0)%" } ?? "—"
    }

    var brightnessSymbol: String {
        guard let brightness else { return "sun.max" }
        return brightness < 34 ? "sun.min.fill" : "sun.max.fill"
    }

    var brightnessDescription: String {
        brightness.map { "\($0)%" } ?? "—"
    }

    var activityDescription: String? {
        guard let idleSeconds else { return nil }
        if idleSeconds < 60 { return "In use now" }
        let minutes = idleSeconds / 60
        return minutes < 60 ? "Idle \(minutes)m" : "Idle \(minutes / 60)h \(minutes % 60)m"
    }

    var diskDescription: String? {
        guard let diskFreeBytes, let diskTotalBytes else { return nil }
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return "\(format(diskFreeBytes)) free of \(format(diskTotalBytes))"
    }

    /// Human-readable list of macOS permissions the Mac agent still needs, by feature.
    var missingPermissions: [String] {
        guard let permissions else { return [] }
        var missing: [String] = []
        if permissions.camera != "granted" { missing.append("Camera (webcam view)") }
        if permissions.screen == false { missing.append("Screen Recording (screenshots)") }
        if permissions.accessibility == false { missing.append("Accessibility (media keys)") }
        if permissions.location != "granted" { missing.append("Location (Wi-Fi name)") }
        return missing
    }
}
