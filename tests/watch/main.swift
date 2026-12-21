import Foundation

/// Synthetic paired processes with independently restartable, lockable stores.
/// No WCSession, user defaults or device keychain is accessed.
private final class Memory: CompanionVault {
    var data: Data?
    var locked = false
    func read() throws -> Data? {
        guard !locked else { throw CompanionFailure.locked }
        return data
    }
    func write(_ value: Data?) throws {
        guard !locked else { throw CompanionFailure.locked }
        data = value
    }
}

@main @MainActor
enum Checks {
    typealias Wire = [String: Any]
    static var checks = 0
    static let secret = "SyntheticPrivateMarker"
    static func check(_ value: @autoclosure () throws -> Bool, _ line: Int = #line) throws {
        let result = try value()
        precondition(result, "failed check at line \(line)")
        checks += 1
    }
    static func denied(_ line: Int = #line, _ op: () throws -> Void) {
        do { try op() } catch { checks += 1; return }
        fatalError("accepted at line \(line)")
    }
    static func scan(_ packet: Wire, extra: [String] = []) throws {
        try check(Set(packet.keys) == ["wc1"])
        let bytes = try PropertyListSerialization.data(fromPropertyList: packet, format: .binary, options: 0)
        for marker in [secret, "watch_sms_", "watch_local_", "watch_call_", "watch_voip_", "pcm_secret",
                       "message_id", "agent_id", "request_id", "call_uuid", "callerName", "sms_data",
                       "watch_direct_routes", "slot_id", "error"] + extra {
            try check(bytes.range(of: Data(marker.utf8)) == nil)
        }
    }
    static func pair(_ phone: CompanionChannel, _ watch: CompanionChannel, rotate: Bool = false) throws {
        let offer = try watch.offer(rotate: rotate)
        let challenge = try phone.enrollmentReply(offer)!
        let confirm = try watch.confirm(challenge)
        let ready = try phone.enrollmentReply(confirm)!
        try watch.finish(ready)
        try check(phone.binding != nil && watch.binding == phone.binding)
        denied { _ = try phone.enrollmentReply(confirm) }
        denied { try watch.finish(ready) }
    }

    static func main() throws {
        let left = Memory(), right = Memory()
        let a = UUID(), b = UUID()
        var time: Double = 1000
        func channel(_ role: CompanionChannel.Role, _ store: Memory) -> CompanionChannel {
            CompanionChannel(role, vault: store, now: { time }, uptime: { time })
        }
        var phone = channel(.phone, left), watch = channel(.watch, right)
        try phone.activate(a)
        try watch.activate(b)
        denied { _ = try watch.seal(["action": "status"], lane: .request) }
        denied { _ = try phone.open(["action": "dial"], lane: .request) }
        denied { _ = try watch.open(["event": "watch_call_state"], lane: .mirror) }
        let stale = try phone.enrollmentReply(watch.offer())!
        time += 16
        denied { _ = try watch.confirm(stale) }
        let attempt = try watch.offer()
        let spoof = try phone.enrollmentReply(attempt)!
        var invalid = spoof["wc1-challenge"] as! Data
        invalid[43] ^= 1
        denied { _ = try watch.confirm(["wc1-challenge": invalid]) }
        try check(phone.binding == nil && watch.binding == nil)
        let pending = try phone.enrollmentReply(watch.offer())!
        var fake = try watch.confirm(pending)["wc1-confirm"] as! Data
        fake[12] ^= 1
        denied { _ = try phone.enrollmentReply(["wc1-confirm": fake]) }
        try check(phone.binding == nil && watch.binding == nil)
        try pair(phone, watch)
        denied { _ = try watch.seal(["oversize": Data(repeating: 1, count: 50_000)], lane: .request) }
        denied { _ = try watch.open(["wc1": Data(repeating: 1, count: 50_000)], lane: .mirror) }
        denied { _ = try phone.seal(["ok": true], lane: .reply) }
        denied { _ = try phone.seal(["action": "dial"], lane: .request) }
        let mirror: Wire = ["event": "watch_call_state", "callerName": secret, "number": secret,
                            "call_uuid": UUID().uuidString, "phase": "incoming"]
        let update: Wire = ["event": "watch_voip_registration", "watch_voip_token": secret, "watch_bundle_id": secret]
        let data = Data((secret + String(repeating: "x", count: 27_950)).utf8)
        let response: Wire = ["sms_data": data, "error": secret, "ok": true,
            "watch_direct_routes": [["pcm_secret": secret, "agent_id": secret]], "pcm_secret": secret]
        for action in ["watch_sms_list","watch_sms_thread","watch_sms_detail","watch_sms_read",
                       "watch_sms_reply_options","watch_sms_reply_send","watch_local_dtmf",
                       "watch_local_answer","watch_local_end","watch_local_reject","watch_phone_end",
                       "watch_local_end_status","dial","cancel_dial","status"] {
            let id = UUID().uuidString
            let original: Wire = ["action": action, "request_id": id, "number": secret,
                "agent_id": secret, "call_uuid": id, "call_id": secret, "slot_id": secret, "message_id": secret,
                "body": secret, "peer": secret, "digit": "8", "lan_version": 1, "expires_at": time + 15]
            let query = try watch.seal(original, lane: .request)
            try scan(query.wire, extra: [id])
            denied { _ = try watch.open(query.wire, lane: .request) }
            denied { _ = try phone.open(query.wire, lane: .endBackup) }
            var bytes = query.wire["wc1"] as! Data
            bytes[34] ^= 1
            denied { _ = try phone.open(["wc1": bytes], lane: .request) }
            denied { _ = try phone.open(["wc1": bytes, "action": action], lane: .request) }
            let received = try phone.open(query.wire, lane: .request)
            try check((received.payload as NSDictionary).isEqual(to: original))
            denied { _ = try phone.open(query.wire, lane: .request) }
            if ["dial", "watch_sms_reply_send", "watch_local_answer"].contains(action) {
                let duplicate = try watch.seal(original, lane: .request)
                denied { _ = try phone.open(duplicate.wire, lane: .request) }
            }
            let reply = try phone.seal(response, lane: .reply, replyingTo: received.reference)
            try scan(reply.wire)
            denied { _ = try watch.open(reply.wire, lane: .reply, replyingTo: Data(repeating: 0, count: 32)) }
            let payload = try watch.open(reply.wire, lane: .reply, replyingTo: query.reference).payload
            try check((payload as NSDictionary).isEqual(to: response))
            denied { _ = try watch.open(reply.wire, lane: .reply, replyingTo: query.reference) }
        }
        let first = try phone.seal(mirror, lane: .mirror)
        let second = try phone.seal(mirror, lane: .mirror)
        try scan(first.wire)
        try check(first.wire["wc1"] as? Data != second.wire["wc1"] as? Data)
        let registration = try watch.seal(update, lane: .update)
        let latest = try watch.seal(update, lane: .update)
        try scan(latest.wire)
        _ = try phone.open(latest.wire, lane: .update)
        denied { _ = try phone.open(registration.wire, lane: .update) }
        let owner = try watch.seal(["event": "watch_call_owner", "call_uuid": secret, "phase": "active"], lane: .update)
        try scan(owner.wire)
        _ = try phone.open(owner.wire, lane: .update)
        let backup = try watch.seal(["action": "watch_local_end", "call_uuid": secret], lane: .endBackup)
        try scan(backup.wire)
        // Reboot both processes. A resumed pair keeps the replay window and delayed queues.
        let binding = phone.binding
        phone = channel(.phone, left)
        watch = channel(.watch, right)
        left.locked = true
        denied { try phone.activate(a) }
        denied { _ = try phone.enrollmentReply(["wc1-offer": Data(repeating: 1, count: 32)]) }
        left.locked = false
        try phone.activate(a)
        try watch.activate(b)
        try pair(phone, watch)
        try check(binding == phone.binding)
        denied { _ = try phone.open(owner.wire, lane: .update) }
        _ = try phone.open(backup.wire, lane: .endBackup)
        denied { _ = try phone.open(backup.wire, lane: .endBackup) }
        right.locked = true
        denied { _ = try watch.open(second.wire, lane: .mirror) }
        right.locked = false
        _ = try watch.open(second.wire, lane: .mirror)
        _ = try watch.open(first.wire, lane: .mirror)
        denied { _ = try watch.open(first.wire, lane: .mirror) }
        let old = try watch.seal(["action": "watch_local_answer", "call_uuid": UUID().uuidString], lane: .request)
        time += 21
        denied { _ = try phone.open(old.wire, lane: .request) }
        let future = try phone.seal(mirror, lane: .mirror)
        time -= 10
        denied { _ = try watch.open(future.wire, lane: .mirror) }
        time += 110
        denied { _ = try watch.open(future.wire, lane: .mirror) }
        let expired = try phone.seal(mirror, lane: .mirror)
        for _ in 0..<128 { _ = try phone.seal(mirror, lane: .mirror) }
        _ = try watch.open(phone.seal(mirror, lane: .mirror).wire, lane: .mirror)
        denied { _ = try watch.open(expired.wire, lane: .mirror) }
        let lateReply = try phone.seal(response, lane: .reply, replyingTo: old.reference)
        let beforeRotation = try watch.seal(update, lane: .update)
        try pair(phone, watch, rotate: true)
        try check(phone.binding != binding)
        denied { _ = try phone.open(beforeRotation.wire, lane: .update) }
        denied { _ = try watch.open(lateReply.wire, lane: .reply, replyingTo: old.reference) }
        // A lost final ack must not dispatch anything. Recover only through another live handshake.
        let rotate = try watch.offer(rotate: true)
        _ = try phone.enrollmentReply(watch.confirm(phone.enrollmentReply(rotate)!))
        let unsynced = try watch.seal(update, lane: .update)
        denied { _ = try phone.open(unsynced.wire, lane: .update) }
        try pair(phone, watch)
        let auth = try watch.seal(["action": "dial", "request_id": UUID().uuidString], lane: .request)
        phone.suspend()
        denied { _ = try phone.open(auth.wire, lane: .request) }
        try phone.activate(a)
        _ = try phone.open(auth.wire, lane: .request)
        phone.suspend()
        try phone.activate(a)
        denied { _ = try phone.open(auth.wire, lane: .request) }
        let beforeSwitch = try watch.seal(update, lane: .update)
        try phone.activate(UUID())
        try check(phone.binding == nil)
        denied { _ = try phone.open(beforeSwitch.wire, lane: .update) }
        let replacement = channel(.watch, Memory())
        try replacement.activate(UUID())
        try pair(phone, replacement)
        denied { _ = try phone.open(beforeSwitch.wire, lane: .update) }
        denied { _ = try watch.open(phone.seal(mirror, lane: .mirror).wire, lane: .mirror) }
        let revoked = try replacement.seal(update, lane: .update)
        try phone.revoke()
        try check(left.data == nil)
        denied { _ = try phone.open(revoked.wire, lane: .update) }
        print("Companion channel passed \(checks) synthetic checks, 15 RPC pairs, mirror, owner, token and end queues")
    }
}
