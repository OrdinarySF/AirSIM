import UserNotifications

/// Only authenticated inbox content can replace the generic encrypted wakeup.
/// Neither delivered userInfo nor the grouping key contains the sender.
final class NotificationService: UNNotificationServiceExtension {
    private let completionLock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var bestContent: UNMutableNotificationContent?

    private func finish(_ content: UNMutableNotificationContent, authenticatedSMS: Bool = false,
                        replacing stale: [String] = []) {
        completionLock.lock()
        let completion = handler
        handler = nil
        completionLock.unlock()
        guard let completion else { return }
        if authenticatedSMS {
            // Only the winning callback may withdraw an earlier notification.
            if !stale.isEmpty {
                content.sound = nil
                content.interruptionLevel = .passive
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: stale)
            }
            content.threadIdentifier = "airsim-sms"
            if !SMSPreviewPreference.enabled {
                content.title = "AirSIM"
                content.subtitle = ""
                content.body = "新短信"
            }
        }
        completion(content)
    }

    override func serviceExtensionTimeWillExpire() {
        if let bestContent { finish(bestContent) }
    }

    private static func inboxFields(_ content: UNNotificationContent) -> [AnyHashable: Any] {
        content.userInfo.filter { ["box", "id", "n", "ct"].contains($0.key as? String ?? "") }
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let content = request.content.mutableCopy() as? UNMutableNotificationContent ?? UNMutableNotificationContent()
        // Never pass through an old or unauthenticated alert, even at timeout.
        content.title = "AirSIM"
        content.subtitle = ""
        content.body = "收到加密通知，请解锁查看"
        content.threadIdentifier = ""
        content.categoryIdentifier = ""
        content.attachments = []
        content.userInfo = Self.inboxFields(request.content)
        handler = contentHandler
        bestContent = content.mutableCopy() as? UNMutableNotificationContent
        guard let info = CloudInbox.open(request.content.userInfo) else { finish(content); return }
        let outcome = E2ESMSPush.open(info, store: KeychainE2EKeyStore.shared)
        guard case .decrypted = outcome, let notification = E2ESMSPush.notification(for: outcome)
        else { finish(content); return }
        content.title = notification.title
        content.subtitle = notification.subtitle ?? ""
        content.body = notification.body
        let carrier = SMSCarrierDelivery(info: info, outcome: outcome)
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            var stale = delivered.filter {
                SMSNotificationIdentity.matches(info, other: CloudInbox.open($0.request.content.userInfo) ?? [:],
                    identifier: $0.request.identifier)
            }.map { $0.request.identifier }
            if let carrier, let prior = Self.carrierCopy(of: carrier, in: delivered) {
                stale.append(prior.request.identifier)
                if carrier.isPreview {
                    // Keep the authenticated numeric delivery for a cold tap.
                    // Its old display might be redacted or predate an opt-out.
                    content.userInfo = Self.inboxFields(prior.request.content)
                    content.title = prior.notification.title
                    content.subtitle = prior.notification.subtitle ?? ""
                    content.body = prior.notification.body
                }
                // Do not pair this notification again with another real SMS.
                content.userInfo["airsim_carrier_pair"] = true
            }
            self.finish(content, authenticatedSMS: true, replacing: stale)
        }
    }

    private struct CarrierCopy {
        let delivery: SMSCarrierDelivery
        let request: UNNotificationRequest
        let notification: E2ESMSPush.Notification
    }

    /// The app can be suspended. Resolve a second transport from validated
    /// push payloads only, never from the displayed title or a guessed number.
    private static func carrierCopy(of current: SMSCarrierDelivery,
                                    in delivered: [UNNotification]) -> CarrierCopy? {
        var candidates: [CarrierCopy] = []
        let cutoff = Date().addingTimeInterval(-90)
        for previous in delivered where previous.date >= cutoff {
            let request = previous.request
            guard request.trigger is UNPushNotificationTrigger, let info = CloudInbox.open(request.content.userInfo),
                  info["event"] as? String == "incoming_sms",
                  info["agent_id"] as? String == current.key.agent,
                  info["delivery_id"] as? String != current.deliveryID,
                  request.content.userInfo["airsim_carrier_pair"] as? Bool != true else { continue }
            let outcome = E2ESMSPush.open(info, store: KeychainE2EKeyStore.shared)
            if case .decrypted = outcome, let item = SMSCarrierDelivery(info: info, outcome: outcome),
               let notification = E2ESMSPush.notification(for: outcome) {
                candidates.append(CarrierCopy(delivery: item, request: request, notification: notification))
            }
        }
        guard let match = current.counterpart(in: candidates.map(\.delivery)) else { return nil }
        return candidates.first { $0.delivery.deliveryID == match.deliveryID }
    }
}
