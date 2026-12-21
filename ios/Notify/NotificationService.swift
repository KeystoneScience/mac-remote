import UserNotifications

/// Adds the webcam photo to brightness alerts. The photo stays on the Mac; this extension
/// fetches it over Tailscale with the Mac's token when the notification arrives.
final class NotificationService: UNNotificationServiceExtension {
    private var content: UNMutableNotificationContent?
    private var contentHandler: ((UNNotificationContent) -> Void)?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let photoID = content.userInfo["photoID"] as? String,
              photoID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
        else { return contentHandler(request.content) }
        self.content = content
        self.contentHandler = contentHandler

        let host = content.userInfo["host"] as? String
        guard let profile = ComputerStore.profiles.first(where: { $0.host == host }) else { return finish() }
        Task {
            if let jpeg = try? await MacRemote.fetch("alerts/photo?id=\(photoID)", timeout: 20, profile: profile) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(photoID).jpg")
                if (try? jpeg.write(to: url)) != nil,
                   let attachment = try? UNNotificationAttachment(
                       identifier: "photo", url: url,
                       options: [UNNotificationAttachmentOptionsTypeHintKey: "public.jpeg"]) {
                    content.attachments = [attachment]
                }
            }
            finish()
        }
    }

    override func serviceExtensionTimeWillExpire() { finish() }

    private func finish() {
        guard let content, let handler = contentHandler else { return }
        contentHandler = nil
        handler(content)
    }
}
