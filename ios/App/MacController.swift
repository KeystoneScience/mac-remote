import SwiftUI
import WidgetKit

/// What the app knows about each Mac, and the one place commands are sent from. Every command and
/// answer belongs to the Mac it was sent to, even if another one is selected by the time it finishes.
@MainActor
final class MacController: ObservableObject {
    enum Sheet: String, Identifiable {
        case camera, screenshot, settings, addComputer
        var id: Self { self }
    }

    enum Level { case brightness, volume }

    @Published private(set) var profiles = ComputerStore.profiles
    @Published private(set) var selectedID = MacRemote.selectedProfile.id
    @Published private(set) var snapshots: [String: MacSnapshot] = [:]
    /// Commands on their way, as "<Mac>/<name>". Only the control that was tapped shows progress.
    @Published private var pending: Set<String> = []
    @Published private(set) var toast: String?
    @Published private(set) var nowPlaying: NowPlayingDetail?
    @Published private(set) var nowPlayingFetchedAt = Date()
    /// Where a slider was dragged to, until the Mac confirms it.
    @Published private(set) var drafts: [Level: Double] = [:]
    @Published var sheet: Sheet?
    @Published var showsLive = false
    @Published var powerConfirm: PowerAction?

    /// Goes up with each command, so a status fetched before it can't overwrite its result.
    private var revisions: [String: Int] = [:]
    private var sending: Set<Level> = []
    private var dragging: Set<Level> = []

    init() {
        for profile in profiles { snapshots[profile.id] = MacRemote.snapshot(for: profile) }
    }

    var profile: MacRemoteProfile { profiles.first { $0.id == selectedID } ?? profiles.first ?? .none }
    var snapshot: MacSnapshot { snapshots[profile.id] ?? MacSnapshot() }
    var status: MacStatus? { snapshot.status }
    var isLinux: Bool { status?.isLinux == true }
    var hasDesktop: Bool { !isLinux || ["virtual", "x11"].contains(status?.desktop ?? "") }
    var isWatching: Bool { status?.brightnessWatch?.armed == true }
    var isPlaying: Bool { nowPlaying?.title != nil }

    // MARK: Computers

    func select(_ profile: MacRemoteProfile) {
        guard profile.id != selectedID else { return }
        selectedID = profile.id
        MacRemote.select(profile)
        nowPlaying = nil
        drafts = [:]
        dragging = []
        Task { await refresh(profile) }
    }

    func reloadProfiles() {
        profiles = ComputerStore.profiles
        if !profiles.contains(where: { $0.id == selectedID }) {
            selectedID = profile.id
            MacRemote.select(profile)
        }
    }

    func rename(_ profile: MacRemoteProfile, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try ComputerStore.rename(profile, to: String(name.prefix(40)))
            reloadProfiles()
        } catch { show(MacRemote.describe(error)) }
    }

    func remove(_ profile: MacRemoteProfile) {
        do {
            try ComputerStore.remove(profile)
            snapshots[profile.id] = nil
            reloadProfiles()
        } catch { show(MacRemote.describe(error)) }
    }

    // MARK: Status

    func refresh(_ profile: MacRemoteProfile) async {
        guard profile.id != MacRemoteProfile.none.id else { return }
        let revision = revisions[profile.id, default: 0]
        let fresh = await MacRemote.refresh(for: profile)
        guard !Task.isCancelled, revision == revisions[profile.id, default: 0] else { return }
        snapshots[profile.id] = fresh
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for profile in profiles { group.addTask { await self.refresh(profile) } }
        }
    }

    func loadNowPlaying() async {
        let profile = profile
        guard let info = try? await MacRemote.nowPlaying(on: profile), !Task.isCancelled, profile.id == self.profile.id else { return }
        nowPlaying = info
        nowPlayingFetchedAt = Date()
    }

    // MARK: Commands

    func isPending(_ name: String) -> Bool { pending.contains("\(profile.id)/\(name)") }

    /// Runs a command on the selected Mac. The same command can't be sent twice at once.
    private func command(_ name: String, success: String? = nil, _ work: @escaping (MacRemoteProfile) async -> MacSnapshot) {
        let profile = profile, key = "\(profile.id)/\(name)"
        guard pending.insert(key).inserted else { return }
        Task {
            revisions[profile.id, default: 0] += 1
            let result = await work(profile)
            revisions[profile.id, default: 0] += 1
            snapshots[profile.id] = result
            pending.remove(key)
            guard profile.id == self.profile.id else { return }
            if let message = result.error ?? result.actionError ?? success { show(message) }
        }
    }

    func perform(_ action: MacAction, success: String? = nil) {
        command(action.rawValue, success: success) { await MacRemote.perform(action, on: $0) }
    }

    func run(_ action: WidgetAction) {
        let on = action.isOn(status)
        switch action {
        case .darkWatch: if on { stopWatching() } else { goDark() }
        case .playPause, .previousTrack, .nextTrack: media(action.macAction(on: on)!)
        default: perform(action.macAction(on: on)!, success: action.confirmation)
        }
    }

    func isPending(_ action: WidgetAction) -> Bool {
        isPending(action.macAction(on: action.isOn(status))?.rawValue ?? "watch")
    }

    func media(_ action: MacAction) {
        perform(action)
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            await loadNowPlaying()
        }
    }

    /// One tap: brightness to 0%, then watch for anyone changing it.
    func goDark() {
        let locks = status?.brightnessWatch?.lockOnChange == true
        command("watch", success: locks ? "Screen dark. The Mac locks if it changes." : "Screen dark. You'll be alerted if it changes.") {
            await MacRemote.setBrightnessWatch(on: true, level: 0, profile: $0)
        }
    }

    func stopWatching() {
        command("watch", success: "Stopped watching") {
            await MacRemote.setBrightnessWatch(on: false, restore: true, profile: $0)
        }
    }

    func setWatch(attachPhoto: Bool? = nil, lockOnChange: Bool? = nil) {
        command("watch-options") {
            await MacRemote.setBrightnessWatch(attachPhoto: attachPhoto, lockOnChange: lockOnChange, profile: $0)
        }
    }

    /// For work that doesn't answer with the Mac's status.
    func attempt(_ name: String, _ work: @escaping () async throws -> String) {
        let key = "\(profile.id)/\(name)"
        guard pending.insert(key).inserted else { return }
        Task {
            do { show(try await work()) } catch { show(MacRemote.describe(error)) }
            pending.remove(key)
        }
    }

    func power(_ action: PowerAction) {
        let profile = profile
        attempt("power") {
            try await MacRemote.power(action, on: profile)
            switch action {
            case .sleep: return "Mac is going to sleep"
            case .restart: return "Mac is restarting"
            case .shutdown: return "Mac is shutting down"
            }
        }
    }

    // MARK: Sliders

    func level(_ level: Level) -> Double {
        if let draft = drafts[level] { return draft }
        switch level {
        case .brightness: return Double(status?.brightness ?? 0)
        case .volume: return status?.muted == true ? 0 : Double(status?.volume ?? 0)
        }
    }

    /// The Mac follows the finger: one request at a time, always ending on the latest position.
    func drag(_ level: Level, to value: Double) {
        drafts[level] = value
        send(level)
    }

    func setDragging(_ level: Level, _ on: Bool) {
        if on { dragging.insert(level) } else {
            dragging.remove(level)
            send(level)
        }
    }

    private func send(_ level: Level) {
        guard drafts[level] != nil, sending.insert(level).inserted else { return }
        let profile = profile
        Task {
            defer { sending.remove(level) }
            var sent: Int?
            while profile.id == self.profile.id, let draft = drafts[level], Int(draft.rounded()) != sent {
                let target = Int(draft.rounded())
                revisions[profile.id, default: 0] += 1
                let result = level == .brightness ? await MacRemote.setBrightness(target, on: profile)
                                                  : await MacRemote.setVolume(target, on: profile)
                revisions[profile.id, default: 0] += 1
                snapshots[profile.id] = result
                sent = target
                if let error = result.error ?? result.actionError {
                    if profile.id == self.profile.id { show(error) }
                    break
                }
            }
            if profile.id == self.profile.id, !dragging.contains(level) { drafts[level] = nil }
        }
    }

    // MARK: Home and widget buttons

    @Published private(set) var widgetButtons = WidgetButtons.load()

    func setWidgetButtons(_ buttons: [WidgetAction]) {
        do {
            try WidgetButtons.save(buttons)
            widgetButtons = buttons
            WidgetCenter.shared.reloadAllTimelines()
        } catch { show(MacRemote.describe(error)) }
    }

    func show(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if toast == message { toast = nil }
        }
    }
}

private extension WidgetAction {
    /// For the ones whose effect can't be seen on the phone.
    var confirmation: String? {
        switch self {
        case .lock: "Mac locked"
        case .displayOff: "Display off"
        case .displayOn: "Waking the display"
        case .playSound: "Playing a sound on the Mac"
        default: nil
        }
    }
}
