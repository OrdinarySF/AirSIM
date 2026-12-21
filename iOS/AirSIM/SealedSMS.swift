import CryptoKit
import Foundation

/// Personal SMS v1. The only shared state with voice is the verified pairing binding.
struct SealedSMS {
    let binding: VoiceBinding

    struct Intent: Encodable {
        let number: String
        let body: String
        let account: String
        let slot: Int
        let subscription: Int
        let time: Int64
    }
    struct Roster<Slot: Decodable>: Decodable {
        let time: Int64
        let slots: [Slot]
    }
    struct Receipt: Decodable {
        let digest: String
        let code: String
        let segments: Int
    }
    struct Envelope: Codable {
        let id: UUID
        let box: String
        let digest: String

        func command(agent: String) -> [String: String] {
            ["command_id": id.uuidString.lowercased(), "target_agent_id": agent,
             "type": "sms_out_v1", "box": box]
        }
    }

    private func context(_ purpose: String, _ id: String) -> Data {
        var data = Data("AirSIM/SMS-Out/v1".utf8)
        for field in [purpose, binding.deviceID, binding.agentID, id] {
            withUnsafeBytes(of: UInt32(field.utf8.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: field.utf8)
        }
        return data
    }

    func seal(_ intent: Intent, id: UUID) throws -> Envelope {
        guard intent.number.range(of: #"^\+?[0-9]{1,80}$"#, options: .regularExpression) != nil,
              !intent.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              intent.body.unicodeScalars.count <= 2000, !intent.account.isEmpty,
              (0..<8).contains(intent.slot), (0..<Int(Int32.max)).contains(intent.subscription)
        else { throw VoiceError.invalid }
        let aad = context("send", id.uuidString.lowercased())
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let key = try binding.smsKey(salt: salt, info: aad)
        let encoded = try JSONEncoder().encode(intent)
        // Fresh per-envelope key, independent CryptoKit nonce, pad to a size bucket.
        let plain = encoded + Data(repeating: 32, count: (512 - encoded.count % 512) % 512)
        let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad)
        guard let combined = sealed.combined else { throw VoiceError.invalid }
        let wire = salt + combined
        guard wire.voiceEncoded.count <= 24576 else { throw VoiceError.invalid }
        return Envelope(id: id, box: wire.voiceEncoded, digest: Data(SHA256.hash(data: wire)).voiceEncoded)
    }

    private func open<T: Decodable>(_ box: String, _ purpose: String, _ id: String) throws -> T {
        guard (81...24576).contains(box.utf8.count) else { throw VoiceError.invalid }
        let base = box.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let wire = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)),
              wire.voiceEncoded == box else { throw VoiceError.invalid }
        let aad = context(purpose, id)
        let key = try binding.smsKey(salt: wire.prefix(32), info: aad)
        let sealed = try AES.GCM.SealedBox(combined: wire.dropFirst(32))
        let data = try AES.GCM.open(sealed, using: key, authenticating: aad)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func roster<Slot: Decodable>(_ box: String, as: Slot.Type, now: Int64) throws -> [Slot] {
        let roster: Roster<Slot> = try open(box, "roster", "")
        guard roster.time >= now - 180, roster.time <= now + 30, roster.slots.count <= 8
        else { throw VoiceError.invalid }
        return roster.slots
    }

    func receipt(_ box: String, for request: Envelope) throws -> Receipt {
        let result: Receipt = try open(box, "receipt", request.id.uuidString.lowercased())
        guard result.digest == request.digest,
              result.code == "sent" ? (1...2000).contains(result.segments) : result.segments == 0
        else { throw VoiceError.invalid }
        return result
    }
}

/// Serialize all composers on the main actor. A crash or transport failure can
/// leave a pending request, never an instruction to send again on another route.
@MainActor
enum SMSAttempts {
    struct Attempt: Codable {
        var id: UUID
        var date: Date
        var agent: String?
        var envelope: SealedSMS.Envelope?
        var line: String?
        var confirmed = false
    }
    private static var active = Set<String>()

    static func key(_ number: String, _ body: String) -> String {
        Data(SHA256.hash(data: Data((number + "\0" + body).utf8))).voiceEncoded
    }

    static func enter(_ key: String) -> Bool { active.insert(key).inserted }
    static func leave(_ key: String) { active.remove(key) }

    private static func file() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("sms-attempts-v1")
    }
    private static func entries() throws -> [String: Attempt] {
        let url = try file()
        let data: Data
        do { data = try PersonalFile(url).read() }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        let records = try JSONDecoder().decode([String: Attempt].self, from: data)
        return records.filter { -$0.value.date.timeIntervalSinceNow < ($0.value.confirmed ? 5 : 600) }
    }
    static func pending(_ key: String) throws -> Attempt? { try entries()[key] }

    static func save(_ attempt: Attempt?, key: String) throws {
        var records = try entries()
        records[key] = attempt
        guard records.count <= 512 else { throw VoiceError.locked }
        try PersonalFile(file()).write(JSONEncoder().encode(records))
    }
}
