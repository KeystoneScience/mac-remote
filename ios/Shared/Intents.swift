import AppIntents
import Foundation

struct LockMacIntent: AppIntent {
    static var title: LocalizedStringResource = "Lock Mac"
    static var description = IntentDescription("Locks your Mac over Tailscale.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.performOrThrow(.lock)
        return .result(dialog: IntentDialog(stringLiteral: "Locked \(status.name)."))
    }
}

struct MacVolumeUpIntent: AppIntent {
    static var title: LocalizedStringResource = "Mac Volume Up"
    static var description = IntentDescription("Turns your Mac's volume up one step.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.performOrThrow(.volumeUp)
        return .result(dialog: IntentDialog(stringLiteral: "Mac volume \(status.volumeDescription)."))
    }
}

struct MacVolumeDownIntent: AppIntent {
    static var title: LocalizedStringResource = "Mac Volume Down"
    static var description = IntentDescription("Turns your Mac's volume down one step.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.performOrThrow(.volumeDown)
        return .result(dialog: IntentDialog(stringLiteral: "Mac volume \(status.volumeDescription)."))
    }
}

struct MacBrightnessUpIntent: AppIntent {
    static var title: LocalizedStringResource = "Mac Brightness Up"
    static var description = IntentDescription("Turns your Mac's screen brightness up one step.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.performOrThrow(.brightnessUp)
        return .result(dialog: IntentDialog(stringLiteral: "Mac brightness \(status.brightnessDescription)."))
    }
}

struct MacBrightnessDownIntent: AppIntent {
    static var title: LocalizedStringResource = "Mac Brightness Down"
    static var description = IntentDescription("Turns your Mac's screen brightness down one step.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.performOrThrow(.brightnessDown)
        return .result(dialog: IntentDialog(stringLiteral: "Mac brightness \(status.brightnessDescription)."))
    }
}

struct SetMacBrightnessIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Mac Brightness"
    static var description = IntentDescription("Sets your Mac's screen brightness to a percentage.")

    @Parameter(title: "Brightness (%)", inclusiveRange: (0, 100)) var level: Int

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.setBrightnessOrThrow(level)
        return .result(dialog: IntentDialog(stringLiteral: "Mac brightness \(status.brightnessDescription)."))
    }
}

struct GetMacBrightnessIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Mac Brightness"
    static var description = IntentDescription("Tells you your Mac's current screen brightness.")

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let snapshot = await MacRemote.refresh()
        if let error = snapshot.error ?? snapshot.actionError { throw MacRemoteError.message(error) }
        guard let brightness = snapshot.status?.brightness else {
            throw MacRemoteError.message("Your Mac didn't report its brightness.")
        }
        return .result(value: brightness, dialog: IntentDialog(stringLiteral: "Mac brightness is \(brightness)%."))
    }
}

struct MacMuteIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Mac Mute"
    static var description = IntentDescription("Mutes or unmutes your Mac.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = try await MacRemote.performOrThrow(.mute)
        return .result(dialog: IntentDialog(stringLiteral: status.muted ? "Mac muted." : "Mac unmuted."))
    }
}

struct MacPlayPauseIntent: AppIntent {
    static var title: LocalizedStringResource = "Play/Pause on Mac"
    static var description = IntentDescription("Presses the Mac's play/pause media key.")

    func perform() async throws -> some IntentResult {
        _ = try await MacRemote.performOrThrow(.playPause)
        return .result()
    }
}

struct CopyToMacIntent: AppIntent {
    static var title: LocalizedStringResource = "Copy to Mac Clipboard"
    static var description = IntentDescription("Puts text on your Mac's clipboard.")

    @Parameter(title: "Text") var text: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await MacRemote.setClipboard(text)
        return .result(dialog: "Copied to your Mac.")
    }
}

struct OpenOnMacIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Link on Mac"
    static var description = IntentDescription("Opens a web link in your Mac's browser.")

    @Parameter(title: "Link") var url: URL

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await MacRemote.open(url)
        return .result(dialog: "Opened on your Mac.")
    }
}

struct SpeakOnMacIntent: AppIntent {
    static var title: LocalizedStringResource = "Speak on Mac"
    static var description = IntentDescription("Has your Mac say something out loud.")

    @Parameter(title: "Text") var text: String

    func perform() async throws -> some IntentResult {
        try await MacRemote.say(text)
        return .result()
    }
}

struct RefreshMacIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh Mac Status"
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        await MacRemote.refresh()
        return .result()
    }
}
