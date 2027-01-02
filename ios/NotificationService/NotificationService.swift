import UserNotifications

/// Opens the sealed push notifications of a webtrees site (module
/// webtrees-mobile-push). Apple, Firebase and the relay only deliver
/// ciphertext with a neutral placeholder; the text comes from here.
class NotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        if let payload = content.userInfo["p"] as? String, let opened = PushKey.open(payload) {
            content.title = opened["title"] as? String ?? content.title
            content.body = opened["body"] as? String ?? ""
            if let id = opened["id"] as? String {
                content.threadIdentifier = opened["type"] as? String ?? id
            }
        }
        contentHandler(content)
    }
}
