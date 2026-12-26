import AppIntents
import Foundation

/// Something a widget button can do. Raw values are saved, so keep them stable.
enum WidgetAction: String, Codable, CaseIterable, Identifiable {
    case darkWatch, lock, mute, volumeDown, volumeUp, brightnessDown, brightnessUp
    case playPause, previousTrack, nextTrack, displayOff, displayOn, keepAwake, playSound

    var id: String { rawValue }

    /// `on` is whether the thing it switches is on now; see `isOn`.
    func title(on: Bool = false) -> String {
        switch self {
        case .darkWatch: on ? "Stop watching" : "Go dark & watch"
        case .lock: "Lock"
        case .mute: on ? "Unmute" : "Mute"
        case .volumeDown: "Volume down"
        case .volumeUp: "Volume up"
        case .brightnessDown: "Brightness down"
        case .brightnessUp: "Brightness up"
        case .playPause: "Play or pause"
        case .previousTrack: "Previous track"
        case .nextTrack: "Next track"
        case .displayOff: "Turn display off"
        case .displayOn: "Wake display"
        case .keepAwake: on ? "Stop keeping awake" : "Keep awake"
        case .playSound: "Find my Mac"
        }
    }

    func symbol(on: Bool = false) -> String {
        switch self {
        case .darkWatch: on ? "stop.fill" : "moon.fill"
        case .lock: "lock.fill"
        case .mute: on ? "speaker.slash.fill" : "speaker.fill"
        case .volumeDown: "speaker.minus.fill"
        case .volumeUp: "speaker.plus.fill"
        case .brightnessDown: "sun.min.fill"
        case .brightnessUp: "sun.max.fill"
        case .playPause: "playpause.fill"
        case .previousTrack: "backward.fill"
        case .nextTrack: "forward.fill"
        case .displayOff: "display"
        case .displayOn: "sparkles.tv.fill"
        case .keepAwake: "cup.and.saucer.fill"
        case .playSound: "bell.and.waves.left.and.right.fill"
        }
    }

    func isOn(_ status: MacStatus?) -> Bool {
        switch self {
        case .darkWatch: status?.brightnessWatch?.armed == true
        case .mute: status?.muted == true
        case .keepAwake: status?.keepAwake == true
        default: false
        }
    }

    /// `on` is the state the button was showing, so a tap does what the button said even if the
    /// Mac changed since the widget was drawn.
    func run(on: Bool) async throws {
        let action: MacAction
        switch self {
        case .darkWatch:
            let snapshot = on ? await MacRemote.setBrightnessWatch(on: false, restore: true)
                              : await MacRemote.setBrightnessWatch(on: true, level: 0)
            if let error = snapshot.error ?? snapshot.actionError { throw MacRemoteError.message(error) }
            return
        case .lock: action = .lock
        case .mute: action = .mute
        case .volumeDown: action = .volumeDown
        case .volumeUp: action = .volumeUp
        case .brightnessDown: action = .brightnessDown
        case .brightnessUp: action = .brightnessUp
        case .playPause: action = .playPause
        case .previousTrack: action = .previousTrack
        case .nextTrack: action = .nextTrack
        case .displayOff: action = .displayOff
        case .displayOn: action = .displayOn
        case .keepAwake: action = on ? .keepAwakeOff : .keepAwakeOn
        case .playSound: action = .playSound
        }
        _ = try await MacRemote.performOrThrow(action)
    }
}

/// Which four buttons the widget shows: top left, top right, bottom left, bottom right.
enum WidgetButtons {
    static let standard: [WidgetAction] = [.lock, .mute, .volumeDown, .volumeUp]

    static func load() -> [WidgetAction] {
        guard let data = SharedKeychain.read("widget.v1"),
              let names = try? JSONDecoder().decode([String].self, from: data)
        else { return standard }
        let saved = names.compactMap(WidgetAction.init)
        return saved.count == standard.count ? saved : standard
    }

    static func save(_ buttons: [WidgetAction]) throws {
        try SharedKeychain.write(JSONEncoder().encode(buttons.map(\.rawValue)), to: "widget.v1")
    }

    /// Puts `action` in a slot. If another slot already has it, the two trade places.
    static func placing(_ action: WidgetAction, at slot: Int, in buttons: [WidgetAction]) -> [WidgetAction] {
        var buttons = buttons
        if let other = buttons.firstIndex(of: action) { buttons[other] = buttons[slot] }
        buttons[slot] = action
        return buttons
    }
}

struct WidgetButtonIntent: AppIntent {
    static var title: LocalizedStringResource = "Mac Widget Button"
    static var isDiscoverable = false

    @Parameter(title: "Action") var action: String
    @Parameter(title: "On") var on: Bool

    init() {}
    init(_ action: WidgetAction, on: Bool) {
        self.action = action.rawValue
        self.on = on
    }

    func perform() async throws -> some IntentResult {
        try await WidgetAction(rawValue: action)?.run(on: on)
        return .result()
    }
}
