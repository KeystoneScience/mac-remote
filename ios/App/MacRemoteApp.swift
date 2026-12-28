import AppIntents
import SwiftUI

@main
struct MacRemoteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    #if DEBUG
    init() {
        PhoneSSHKey.prepareForDevelopmentInstall()
    }
    #endif

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct MacRemoteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: LockMacIntent(),
                    phrases: ["Lock my Mac with \(.applicationName)", "\(.applicationName) lock"],
                    shortTitle: "Lock Mac", systemImageName: "lock.laptopcomputer")
        AppShortcut(intent: MacVolumeUpIntent(),
                    phrases: ["Turn up my Mac with \(.applicationName)"],
                    shortTitle: "Mac Volume Up", systemImageName: "speaker.plus.fill")
        AppShortcut(intent: MacVolumeDownIntent(),
                    phrases: ["Turn down my Mac with \(.applicationName)"],
                    shortTitle: "Mac Volume Down", systemImageName: "speaker.minus.fill")
        AppShortcut(intent: MacMuteIntent(),
                    phrases: ["Mute my Mac with \(.applicationName)"],
                    shortTitle: "Mute Mac", systemImageName: "speaker.slash.fill")
        AppShortcut(intent: MacPlayPauseIntent(),
                    phrases: ["Pause my Mac with \(.applicationName)", "Play my Mac with \(.applicationName)"],
                    shortTitle: "Play/Pause Mac", systemImageName: "playpause.fill")
    }
}
