import SwiftUI
import UIKit
import UserNotifications

/// Registers for push notifications and hands the device token to each Mac's agent,
/// which then sends alerts (brightness watch, battery) straight to this app via APNs.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Task { await PushRegistration.requestAndRegister() }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(token, forKey: PushRegistration.tokenKey)
        Task { await PushRegistration.upload(token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushRegistration.lastError = error.localizedDescription
    }

    /// Tapping a brightness alert opens its photo.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let eventID = info["eventID"] as? String else { return }
        let host = info["host"] as? String
        await MainActor.run { AlertRouter.shared.tapped = .init(eventID: eventID, host: host) }
    }

    /// Show alerts even while the app is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

enum PushRegistration {
    static let tokenKey = "push.deviceToken.v1"
    static var lastError: String?

    static func requestAndRegister() async {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["MACREMOTE_NO_PROMPT"] != nil { return }
        #endif
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else { return }
        await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
    }

    /// Re-sends the saved token (e.g. the Mac was unreachable at launch).
    static func uploadSaved() async {
        guard let token = UserDefaults.standard.string(forKey: tokenKey) else { return }
        await upload(token)
    }

    static func upload(_ token: String) async {
        for profile in ComputerStore.profiles {
            // Macs running an older agent answer 404; that's fine.
            _ = try? await MacRemote.fetch("push/register", method: "POST", json: ["token": token], profile: profile)
        }
    }
}
