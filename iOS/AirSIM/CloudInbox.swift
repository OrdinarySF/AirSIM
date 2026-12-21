import CryptoKit
import Foundation

/// Reconstruct the old authenticated SMS model in memory only. Neither the
/// notification extension nor the app accepts legacy clear fields from APNs.
enum CloudInbox {
    static func open(_ userInfo: [AnyHashable:Any], agents: [String]? = nil,
                     store: any E2EKeyStoring = KeychainE2EKeyStore.shared) -> [AnyHashable:Any]? {
        guard let id = userInfo["id"] as? String, id.utf8.count == 43,
              let box = userInfo["box"] as? String, box.utf8.count <= 1024,
              let nonce = userInfo["n"] as? String, nonce.utf8.count == 16,
              let ct = userInfo["ct"] as? String, ct.utf8.count <= 3300 else { return nil }
        for agent in agents ?? (try? KeychainE2EKeyStore.shared.activeAgents()) ?? [] {
            guard let record = try? store.record(agentID: agent) else { continue }
            let key = SymmetricKey(data: record.key)
            guard let channel = try? CloudBox(root: key, device: record.deviceID, agent: agent),
                  let metadata = try? channel.open("inbox", id, box, age: 86400),
                  let delivery = metadata["delivery_id"] as? String,
                  channel.alias("delivery", delivery) == id,
                  metadata["digest"] as? String == CloudBox.digest(nonce+"."+ct) else { continue }
            let envelope: [String:Any] = ["v":1,"kid":E2ESMS.kid(of: key),"n":nonce,"ct":ct]
            guard let sealed = E2ESMS.Envelope(envelope),
                  let sms = try? E2ESMS.open(sealed, key: key, deviceID: record.deviceID, agentID: agent,
                                             deliveryID: delivery) else { continue }
            return ["event":"incoming_sms","delivery_id":delivery,"agent_id":agent,
                    "timestamp":sms.timestamp,"e2e":envelope]
        }
        return nil
    }
}
