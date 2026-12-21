import Foundation
import CryptoKit
import Security

// Platform boundaries only; the coordinator and notifier below are production code.
struct Sound { static let `default` = Sound() }
enum Interruption { case active, passive }
class UNNotificationContent {
    var userInfo: [AnyHashable: Any] = [:]
}
final class UNMutableNotificationContent: UNNotificationContent {
    var title = "", subtitle = "", body = ""
    var sound: Sound?; var interruptionLevel = Interruption.active
    var categoryIdentifier = "", threadIdentifier = ""
    var attachments: [String] = []
    func mutableCopy() -> Any {
        let copy = UNMutableNotificationContent()
        copy.title = title; copy.subtitle = subtitle; copy.body = body; copy.userInfo = userInfo
        copy.sound = sound; copy.interruptionLevel = interruptionLevel
        copy.threadIdentifier = threadIdentifier; copy.categoryIdentifier = categoryIdentifier
        return copy
    }
}
struct UNNotificationRequest {
    let identifier: String
    let content: UNMutableNotificationContent
    let trigger: Any?
}
struct UNNotification { let request: UNNotificationRequest; var date = Date() }
class UNPushNotificationTrigger {}
class UNNotificationServiceExtension {
    func didReceive(_ request: UNNotificationRequest, withContentHandler handler: @escaping (UNNotificationContent) -> Void) {}
    func serviceExtensionTimeWillExpire() {}
}
@MainActor final class UIApplication {
    static let shared = UIApplication()
    enum State { case active, background }
    var applicationState = State.background
}
final class UNUserNotificationCenter {
    static let shared = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { shared }
    var requests: [UNNotificationRequest] = []
    var removed: [String] = []
    var delivered: [UNNotification] = []
    var deferDelivery = false
    var pendingDelivery: (([UNNotification]) -> Void)?
    func deliveredNotifications() async -> [UNNotification] { delivered }
    func getDeliveredNotifications(completionHandler: @escaping ([UNNotification]) -> Void) {
        if deferDelivery { pendingDelivery = completionHandler }
        else { completionHandler(delivered) }
    }
    func add(_ request: UNNotificationRequest) { requests.append(request) }
    func removeDeliveredNotifications(withIdentifiers ids: [String]) { removed += ids }
    func removePendingNotificationRequests(withIdentifiers ids: [String]) { removed += ids }
}
@MainActor enum CloudSignalingPreference {
    static var enabled = false
    static func isEnabled() -> Bool { enabled }
}
struct Readiness { var alertTokenReady: Bool }
@MainActor final class VoIPPushController {
    static let shared = VoIPPushController()
    var ready = false
    func registrationReadiness() -> Readiness { .init(alertTokenReady: ready) }
}
struct SMSMessage {
    var id: String
    var sourceAgentID: String?
    var deliveryID: String?
    var simDeliveryLabel = "SIM 1"
    var content = "fixture"
    var sender = "fixture"
    var timestamp = Date()
    var simSlot: String?
}
enum IncomingSMSNotificationTarget {
    static func localUserInfo(for message: SMSMessage) -> [AnyHashable: Any] {
        ["event": "incoming_sms", "agent_id": message.sourceAgentID ?? "", "delivery_id": message.deliveryID ?? ""]
    }
}
// PRODUCTION_EXTENSION
// PRODUCTION_NOTIFIERS

@main struct Checks {
    // Build the authenticated wire format without any APNs or network I/O.
    static func wire(_ delivery: String, agent: String = "A", sender: String = "fixture",
                     text: String = "fixture", seconds: Int = 0, slot: String = "SIM 1",
                     truncated: Bool = false) throws -> [AnyHashable: Any] {
        let key = SymmetricKey(data: Data(0..<32))
        let plain = try JSONSerialization.data(withJSONObject: [
            "sender": sender, "content": text, "timestamp": "2026-12-13T18:13:0\(seconds).000Z",
            "truncated": truncated, "sim_slot": slot
        ])
        let aad = Data("AirSIM-E2E/v1|incoming_sms|device|\(agent)|\(delivery)".utf8)
        let sealed = try AES.GCM.seal(plain, using: E2ESMS.subkey(key, purpose: "sms-in"), authenticating: aad)
        let n = E2ESMS.base64URL(Data(sealed.nonce))
        let ct = E2ESMS.base64URL(sealed.ciphertext + sealed.tag)
        let channel = try CloudBox(root: key, device: "device", agent: agent)
        let id = channel.alias("delivery", delivery)
        let box = try channel.seal("inbox", id, ["delivery_id": delivery, "digest": CloudBox.digest(n+"."+ct)])
        return ["id": id, "box": box, "n": n, "ct": ct]
    }

    @MainActor static func main() async throws {
        for id in ["A", "B", "redmi"] {
            try KeychainE2EKeyStore.shared.save(.init(key: Data(0..<32), deviceID: "device"), agentID: id)
        }

        var count = 0
        func check(_ result: Bool, _ message: String) { count += 1; precondition(result, message) }
        check(SMSPreviewPreference.enabled, "fresh and 220 missing record default on")
        check(FixtureKeychain.choice == Data([1]), "default is readable by both processes")
        FixtureKeychain.choice = nil
        FixtureKeychain.concurrentChoice = Data([0])
        check(!SMSPreviewPreference.enabled && FixtureKeychain.choice == Data([0]), "initialization cannot overwrite a concurrent opt-out")
        FixtureKeychain.choice = Data([1])
        check(SMSPreviewPreference.enabled, "220 explicit on")
        check(SMSPreviewPreference.set(false) && FixtureKeychain.choice == Data([0]), "221 explicit off is durable")
        for bad in [Data(), Data([1, 0]), Data([2])] {
            FixtureKeychain.choice = bad
            check(SMSPreviewPreference.current == nil && FixtureKeychain.choice == bad, "preserve invalid record and hide")
        }
        FixtureKeychain.choice = nil
        for error in [errSecInteractionNotAllowed, errSecMissingEntitlement, errSecDecode, errSecNotAvailable] {
            FixtureKeychain.readError = error
            check(SMSPreviewPreference.current == nil && FixtureKeychain.choice == nil, "never initialize on lookup failure")
        }
        FixtureKeychain.readError = nil
        FixtureKeychain.addError = errSecMissingEntitlement
        check(!SMSPreviewPreference.enabled, "not-found without permission to initialize is not a default")
        check(!SMSPreviewPreference.set(false), "failed first write")
        FixtureKeychain.addError = nil
        check(!SMSPreviewPreference.enabled && FixtureKeychain.choice == nil, "failed write must not reopen as default")
        check(SMSPreviewPreference.set(true) && SMSPreviewPreference.enabled, "retry succeeds")
        FixtureKeychain.updateError = errSecNotAvailable
        check(!SMSPreviewPreference.set(false) && !SMSPreviewPreference.enabled, "failed update hides even if old value was on")
        FixtureKeychain.updateError = nil
        check(FixtureKeychain.items["AirSIM.SMSPreview.v1"]?["pending"] != nil, "another process sees interrupted save")
        check(SMSPreviewPreference.set(false) && !SMSPreviewPreference.enabled, "retry opt-out")
        FixtureKeychain.readError = errSecItemNotFound
        check(!SMSPreviewPreference.set(true) && !SMSPreviewPreference.enabled, "verify actual persisted bytes without initializing")
        FixtureKeychain.readError = nil
        check(SMSPreviewPreference.set(true) && SMSPreviewPreference.enabled, "explicit on")
        FixtureKeychain.locked = true
        check(!SMSPreviewPreference.enabled && !SMSPreviewPreference.set(true), "locked Keychain")
        FixtureKeychain.locked = false
        check(!SMSPreviewPreference.enabled && SMSPreviewPreference.set(true), "failed write stays hidden until retry")
        let suite = "airsim-notification-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let c = SMSNotificationCoordinator(defaults: defaults)
        let n = IncomingSMSNotifier(coordinator: c)
        let center = UNUserNotificationCenter.current()
        let local = SMSMessage(id: "local-lan", sourceAgentID: "A", deliveryID: "delivery1")
        n.notify(message: local, displayName: "Contact", appIsActive: false)
        n.notify(message: .init(id: "local-ble", sourceAgentID: "A", deliveryID: "delivery1"), displayName: "Number", appIsActive: false)
        check(center.requests.count == 1, "LAN and BLE copies alert once, independent of record ID or display name")
        check(center.requests[0].content.title == "Contact" && center.requests[0].content.body == "fixture", "local preview")
        check(c.claimRemotePresentation(agentID: "A", deliveryID: "delivery1") == .replaceLocal, "late foreground APNs must not alert again")
        check(center.removed.contains(center.requests[0].identifier), "late APNs withdraws the local copy")
        c.markPush(agentID: "A", deliveryID: "delivery2")
        check(c.claimRemotePresentation(agentID: "A", deliveryID: "delivery2") == .alert, "receipt before willPresent must retain first banner")
        check(c.claimRemotePresentation(agentID: "A", deliveryID: "delivery2") == .ignore, "APNs replay suppresses second banner")
        let reopened = SMSNotificationCoordinator(defaults: defaults)
        check(reopened.claimRemotePresentation(agentID: "A", deliveryID: "delivery2") == .ignore, "foreground presentation claim survives relaunch")
        check(reopened.claimRemotePresentation(agentID: "B", deliveryID: "delivery2") == .alert, "different source device must not be suppressed")
        check(reopened.claimLocal(agentID: "A", deliveryID: "delivery2") == nil, "push-first suppresses sync alert")
        check(reopened.claimLocal(agentID: "A", deliveryID: "delivery3") != nil, "different delivery still alerts")
        reopened.markPush(agentID: nil, deliveryID: "legacy")
        check(reopened.claimLocal(agentID: "A", deliveryID: "legacy") == nil, "legacy push prevents local duplicate")
        check(reopened.claimRemotePresentation(agentID: "A", deliveryID: "legacy") == .alert, "legacy receipt allows first presentation")
        check(reopened.claimRemotePresentation(agentID: "A", deliveryID: "legacy") == .ignore, "legacy claim is retained")
        CloudSignalingPreference.enabled = true
        VoIPPushController.shared.ready = true
        let cloud = SMSMessage(id: "cloud", sourceAgentID: "A", deliveryID: "cloud")
        let pushedContent = UNMutableNotificationContent()
        pushedContent.userInfo = try wire("cloud")
        center.delivered = [.init(request: .init(identifier: "remote-cloud", content: pushedContent, trigger: UNPushNotificationTrigger()))]
        n.notify(message: cloud, displayName: "Number", appIsActive: false)
        try? await Task.sleep(nanoseconds: 2_200_000_000)
        check(center.requests.count == 1, "system-delivered APNs without host receipt must suppress two-second fallback")
        check(c.hasPush(agentID: "A", deliveryID: "cloud"), "system-delivered APNs repairs the receipt ledger")
        center.delivered = []
        n.notify(message: .init(id: "lost-push", sourceAgentID: "A", deliveryID: "lost-push"), displayName: "Number", appIsActive: false)
        try? await Task.sleep(nanoseconds: 2_200_000_000)
        check(center.requests.count == 2, "failed/misconfigured cloud delivery retains local fallback")
        let late = UNMutableNotificationContent()
        late.userInfo = try wire("lost-push")
        late.sound = .default
        center.delivered = [.init(request: center.requests.last!)]
        var completions = 0
        var lateResult: UNMutableNotificationContent?
        NotificationService().didReceive(.init(identifier: "late-remote", content: late, trigger: UNPushNotificationTrigger())) { lateResult = $0 as? UNMutableNotificationContent; completions += 1 }
        check(completions == 1 && lateResult?.sound == nil && lateResult?.interruptionLevel == .passive, "late APNs replaces local quietly while host is suspended")
        check(center.removed.contains(center.requests.last!.identifier), "extension removes matching local duplicate")
        let legacyID = SMSNotificationCoordinator.localIdentifier(agentID: "A", deliveryID: "lost-push")
        check(SMSNotificationIdentity.matches(CloudInbox.open(late.userInfo)!, other: [:], identifier: legacyID), "old local notification with no userInfo is recognized")
        check(!SMSNotificationIdentity.matches(CloudInbox.open(late.userInfo)!, other: [:], identifier: "airsim.sms.unrelated"), "unrelated local notification is preserved")
        let anotherDelivery: [AnyHashable: Any] = ["event": "incoming_sms", "agent_id": "A", "delivery_id": "different"]
        check(!SMSNotificationIdentity.matches(CloudInbox.open(late.userInfo)!, other: anotherDelivery, identifier: "remote"), "different message from same phone is preserved")
        check(!SMSNotificationIdentity.matches(["event": "incoming_sms"], other: late.userInfo, identifier: legacyID), "missing identity never broadly deletes notifications")
        center.delivered = [.init(request: .init(identifier: "prior-apns", content: late, trigger: UNPushNotificationTrigger()))]
        let replay = UNMutableNotificationContent()
        replay.userInfo = late.userInfo
        replay.sound = .default
        let replayResult = receive(replay)
        check(replayResult.sound == nil && replayResult.interruptionLevel == .passive && center.removed.contains("prior-apns"), "APNs retry replaces previous APNs quietly")
        let unrelated = UNMutableNotificationContent()
        unrelated.userInfo = try wire("lost-push", agent: "B")
        unrelated.sound = .default
        check(receive(unrelated).sound != nil, "another device's matching delivery ID remains audible")
        let timeout = NotificationService()
        center.deferDelivery = true
        timeout.didReceive(.init(identifier: "timeout", content: unrelated, trigger: nil)) {
            check(($0 as? UNMutableNotificationContent)?.body == "收到加密通知，请解锁查看", "timeout is generic")
            completions += 1
        }
        timeout.serviceExtensionTimeWillExpire()
        let priorValid = UNNotificationRequest(identifier: "timeout-prior", content: unrelated, trigger: UNPushNotificationTrigger())
        center.pendingDelivery?([.init(request: priorValid)])
        check(completions == 2, "extension timeout and late callback complete only once")
        check(!center.removed.contains("timeout-prior"), "timeout cannot remove a verified, previously delivered copy")
        center.deferDelivery = false
        center.delivered = []
        CloudSignalingPreference.enabled = false
        n.notify(message: .init(id: "local-only", sourceAgentID: "A", deliveryID: "local-only"), displayName: "Number", appIsActive: false)
        check(center.requests.count == 3, "cloud-disabled local sync retains fallback")
        CloudSignalingPreference.enabled = true
        VoIPPushController.shared.ready = false
        n.notify(message: .init(id: "no-token", sourceAgentID: "A", deliveryID: "no-token"), displayName: "Number", appIsActive: false)
        check(center.requests.count == 4, "missing alert token permits local notification")
        n.notify(message: .init(id: "active", sourceAgentID: "A", deliveryID: "active"), displayName: "Number", appIsActive: true)
        check(center.requests.count == 4, "foreground sync does not create a local notification")

        // The two APNs in the Redmi case arrived eight seconds apart, but
        // the timestamps in the payloads are just two seconds apart.
        func carrier(_ id: String, _ sender: String, _ text: String, _ seconds: Int, slot: String = "") -> UNMutableNotificationContent {
            let content = UNMutableNotificationContent()
            content.title = sender
            content.body = text
            content.subtitle = slot
            content.sound = .default
            content.userInfo = try! wire(id, agent: "redmi", sender: sender, text: text, seconds: seconds, slot: slot)
            return content
        }
        let text = "运营商回复。。"
        func evidence(_ content: UNMutableNotificationContent) -> SMSCarrierDelivery {
            let info = CloudInbox.open(content.userInfo)!
            return SMSCarrierDelivery(info: info, outcome: E2ESMSPush.open(info, store: KeychainE2EKeyStore.shared))!
        }
        let pdu = carrier("modem", "10000", text + String(repeating: "\0", count: 9), 1, slot: "SIM 2")
        let preview = carrier("miui", "中国电信", "[6条]" + text, 3)
        func present(_ sms: UNMutableNotificationContent) -> SMSNotificationCoordinator.RemotePresentation {
            let item = evidence(sms)
            return c.claimRemotePresentation(agentID: item.key.agent, deliveryID: item.deliveryID, carrier: item)
        }
        c.markPush(agentID: "redmi", deliveryID: "miui")
        c.markPush(agentID: "redmi", deliveryID: "modem")
        check(present(preview) == .alert, "receipt does not consume the first alert")
        check(present(pdu) == .replaceLocal, "late numeric APNs updates the list without another banner")
        check(present(pdu) == .ignore, "retry of the corrected delivery stays silent")
        check(present(carrier("real2", "10000", text, 4, slot: "SIM 2")) == .alert,
              "the same preview must not consume a second real message")
        let localCarrier = carrier("local-carrier", "10000", "余额", 1, slot: "SIM 2")
        check(c.claimLocal(agentID: "redmi", deliveryID: "local-carrier", carrier: evidence(localCarrier)) != nil,
              "local fallback can claim a carrier SMS")
        check(present(carrier("alias-carrier", "中国电信", "[7条]余额", 3)) == .replaceLocal,
              "a late carrier alias after local delivery does not ring twice")
        check(center.removed.contains(SMSNotificationCoordinator.localIdentifier(agentID: "redmi", deliveryID: "local-carrier")),
              "local duplicate is withdrawn by the original ID")
        func delivered(_ item: UNMutableNotificationContent, _ id: String) -> UNNotification {
            .init(request: .init(identifier: id, content: item, trigger: UNPushNotificationTrigger()),
                  date: Date().addingTimeInterval(-8))
        }
        @discardableResult
        func receive(_ item: UNMutableNotificationContent) -> UNMutableNotificationContent {
            var result: UNMutableNotificationContent?
            NotificationService().didReceive(.init(identifier: "remote", content: item,
                                                     trigger: UNPushNotificationTrigger())) {
                result = $0 as? UNMutableNotificationContent
            }
            return result!
        }
        let sealed = carrier("sealed", "10000", text, 1, slot: "SIM 2")
        let shown = receive(sealed)
        check(shown.title == "10000" && shown.subtitle == "接收于 SIM 2" && shown.body == text, "verified push preview")
        let forged = UNMutableNotificationContent()
        forged.userInfo = ["event": "incoming_sms", "sender": "forged", "content": text]
        forged.title = "forged"; forged.body = text
        let placeholder = "收到加密通知，请解锁查看"
        check(receive(forged).body == placeholder, "reject unsealed alert")
        forged.userInfo = sealed.userInfo
        forged.userInfo["ct"] = String(repeating: "a", count: 100)
        check(receive(forged).body == placeholder, "reject changed ciphertext")
        FixtureKeychain.locked = true
        check(receive(sealed).body == placeholder, "no preview before first unlock")
        FixtureKeychain.locked = false
        FixtureKeychain.readError = errSecInteractionNotAllowed
        check(receive(sealed).body == "新短信", "unavailable preference hides authenticated body")
        n.notify(message: .init(id: "error", sourceAgentID: "A", deliveryID: "error"), displayName: "Contact", appIsActive: false)
        check(center.requests.last?.content.body == "新短信", "local preview also fails closed")
        FixtureKeychain.readError = nil
        check(SMSPreviewPreference.set(false), "switch off")
        n.notify(message: .init(id: "hidden", sourceAgentID: "A", deliveryID: "hidden"), displayName: "Contact", appIsActive: false)
        let hiddenLocal = center.requests.last!.content
        check(hiddenLocal.title == "AirSIM" && hiddenLocal.subtitle.isEmpty && hiddenLocal.body == "新短信", "local opt-out")
        let hidden = receive(sealed)
        check(hidden.title == "AirSIM" && hidden.subtitle.isEmpty && hidden.body == "新短信", "cloud opt-out")
        center.delivered = [delivered(shown, "visible-before-opt-out")]
        let hiddenPair = receive(preview)
        check(hiddenPair.title == "AirSIM" && hiddenPair.body == "新短信" && hiddenPair.subtitle.isEmpty
              && hiddenPair.interruptionLevel == .passive, "late carrier copy cannot undo opt-out")
        check(SMSPreviewPreference.set(true), "switch on")
        sealed.title = "stale"; sealed.subtitle = "stale"; sealed.body = placeholder
        for prior in [hidden, sealed] {
            prior.userInfo["sender"] = "untrusted"
            center.delivered = [delivered(prior, "placeholder-before-opt-in")]
            let restored = receive(preview)
            check(restored.title == "10000" && restored.subtitle == "接收于 SIM 2" && restored.body == text
                  && restored.userInfo["sender"] == nil && restored.interruptionLevel == .passive,
                  "rebuild numeric preview from authenticated fields after opt-in or timeout")
        }
        center.delivered = [delivered(shown, "will-disable")]
        center.deferDelivery = true
        var delayed: UNMutableNotificationContent?
        let service = NotificationService()
        service.didReceive(.init(identifier: "deferred", content: preview, trigger: UNPushNotificationTrigger())) {
            delayed = $0 as? UNMutableNotificationContent
        }
        check(SMSPreviewPreference.set(false), "disable while notification is in flight")
        center.pendingDelivery?(center.delivered)
        check(delayed?.body == "新短信", "final delivery honors latest preference")
        center.deferDelivery = false
        check(SMSPreviewPreference.set(true), "restore preview")
        center.delivered = [delivered(preview, "preview-first")]
        let numeric = receive(carrier("numeric", "10000", text, 1, slot: "SIM 2"))
        check(numeric.sound == nil && numeric.interruptionLevel == .passive && center.removed.contains("preview-first"),
              "suspended host, only the numeric notification remains")
        check(numeric.title == "10000" && numeric.subtitle == "接收于 SIM 2", "numeric sender and SIM win")
        center.delivered = [delivered(pdu, "number-first")]
        let latePreview = receive(carrier("late-preview", "中国电信", "[4条]" + text, 3))
        check(latePreview.sound == nil && latePreview.title == "10000" && latePreview.subtitle == "接收于 SIM 2"
              && center.removed.contains("number-first"), "late preview cannot replace a real number with a name")
        check(latePreview.userInfo["sender"] == nil &&
              CloudInbox.open(latePreview.userInfo)?["delivery_id"] as? String == "modem" && latePreview.body == text,
              "tap after cold launch can resolve the original, even without history")
        let wrongSlot = carrier("other-slot", "中国电信", text, 3, slot: "SIM 1")
        check(receive(wrongSlot).sound != nil, "explicitly different SIM must alert")
        let truncated = carrier("truncated", "中国电信", text, 3)
        truncated.userInfo = try wire("truncated", agent: "redmi", sender: "中国电信", text: text, seconds: 3, truncated: true)
        check(receive(truncated).sound != nil, "partial content must not match")
        center.delivered.append(delivered(carrier("another", "10001", text, 2), "other-number"))
        let ambiguous = carrier("ambiguous", "中国电信", text, 3)
        check(receive(ambiguous).sound != nil && !center.removed.contains("other-number"), "do not guess between two numbers")
        center.delivered = [delivered(latePreview, "paired")]
        let next = carrier("next", "10000", text, 4)
        check(receive(next).sound != nil && !center.removed.contains("paired"), "a consumed preview cannot hide a new SMS")
        print("Notification ownership: \(count) checks passed")
    }
}
