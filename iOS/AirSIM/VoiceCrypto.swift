import CryptoKit
import Foundation

enum VoiceError: LocalizedError {
    case pairing, locked, invalid

    var errorDescription: String? {
        switch self {
        case .pairing: return "请先在两端核对语音指纹，才能使用云端通话、短信和设备状态。若无指纹，请更新两端及 Relay 并重新云端配对。"
        case .locked: return "无法读取或保存语音密钥，请解锁后重试。"
        case .invalid: return "云端语音认证失败，已停止传输。请检查两端版本、Relay 和语音指纹。"
        }
    }
}

private func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

private func field(_ text: String) -> Data {
    bytes(UInt32(text.utf8.count)) + Data(text.utf8)
}

extension Data {
    var voiceEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init(voiceValue: String?) throws {
        guard let text = voiceValue, text.utf8.count == 43,
              let data = Data(base64Encoded: text.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="),
              data.count == 32, data.voiceEncoded == text else { throw VoiceError.invalid }
        self = data
    }
}

/// Stored only as app-private Keychain data. Never put this record in a registration or push.
struct VoiceBinding: Codable, Sendable {
    let deviceID: String
    let agentID: String
    let relay: String
    private let root: Data
    var verified = false

    init(deviceID: String, agentID: String, relay: String, root: SymmetricKey) {
        self.deviceID = deviceID
        self.agentID = agentID
        self.relay = relay
        self.root = root.withUnsafeBytes { Data($0) }
    }

    static func pair(shared: SharedSecret, sessionID: String, client: Data, server: Data,
                     deviceID: String, agentID: String, relay: String) -> Self {
        let info = Data("AirSIMVoicePair/v1".utf8) + client + server + field(deviceID) + field(agentID)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(sessionID.utf8),
                                                 sharedInfo: info, outputByteCount: 32)
        return Self(deviceID: deviceID, agentID: agentID, relay: relay, root: key)
    }

    var fingerprint: String {
        let digest = SHA256.hash(data: Data("AirSIMVoiceVerify/v1".utf8) + root)
        return digest.prefix(16).enumerated().map { index, byte in
            (index > 0 && index.isMultiple(of: 2) ? " " : "") + String(format: "%02X", byte)
        }.joined()
    }

    fileprivate func key() throws -> SymmetricKey {
        guard verified, root.count == 32, !deviceID.isEmpty, !agentID.isEmpty else { throw VoiceError.pairing }
        return SymmetricKey(data: root)
    }

    func cloud() throws -> CloudBox {
        try CloudBox(root: key(), device: deviceID, agent: agentID)
    }

    func smsKey(salt: Data, info: Data) throws -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: try key(), salt: salt, info: info, outputByteCount: 32)
    }

    func dialMAC(command: UUID, number: String, account: String?, time: UInt64) throws -> String {
        let normalized = number.trimmingCharacters(in: .whitespacesAndNewlines).filter { !" ()-".contains($0) }
        var message = Data("AirSIMVoiceDial/v1".utf8) + field(deviceID) + field(agentID)
        message += field(command.uuidString.lowercased()) + field(normalized) + field(account ?? "") + bytes(time)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: try key())).voiceEncoded
    }
}

/// One iPhone handshake and one pair of counters per media connection. Media queue only.
final class VoiceSession {
    struct Call {
        let id: String
        let uuid: UUID
        let generation: UInt64
        let outgoing: Bool
    }

    let binding: VoiceBinding
    let call: Call
    private let root: SymmetricKey
    private let prefix: Data
    let clientNonce: Data
    private var challenge: Data?
    var hasChallenge: Bool { challenge != nil }
    private var tx: SymmetricKey?
    private var rx: SymmetricKey?
    private var sent: UInt64 = 0
    private var received: UInt64?
    private(set) var authenticated = false

    init(binding: VoiceBinding, call: Call, random: SymmetricKey = SymmetricKey(size: .bits256)) throws {
        guard !call.id.isEmpty, call.generation > 0, random.bitCount == 256 else { throw VoiceError.invalid }
        self.binding = binding
        self.call = call
        root = try binding.key()
        clientNonce = random.withUnsafeBytes { Data($0) }
        var data = Data("AirSIMVoice/v1".utf8) + field(binding.deviceID) + field(binding.agentID)
        data += field(call.id) + field(call.uuid.uuidString.lowercased()) + bytes(call.generation)
        prefix = data + field(call.outgoing ? "outgoing" : "incoming") + clientNonce
    }

    private func verify(_ mac: String?, label: String, nonce: Data) throws {
        let tag = try Data(voiceValue: mac)
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data(label.utf8) + prefix + nonce,
                                                     using: root) else { throw VoiceError.invalid }
    }

    /// Duplicate controls may retransmit a proof. They must never reinstall traffic keys.
    func answer(echo: String?, server: String?, mac: String?) throws -> String {
        let nonce = try Data(voiceValue: server)
        guard try Data(voiceValue: echo) == clientNonce, challenge == nil || challenge == nonce else {
            throw VoiceError.invalid
        }
        try verify(mac, label: "A", nonce: nonce)
        challenge = nonce
        return Data(HMAC<SHA256>.authenticationCode(for: Data("I".utf8) + prefix + nonce, using: root)).voiceEncoded
    }

    func acknowledge(_ mac: String?) throws {
        guard let nonce = challenge else { throw VoiceError.invalid }
        try verify(mac, label: "K", nonce: nonce)
        guard !authenticated else { return }
        let salt = Data(SHA256.hash(data: prefix + nonce))
        func traffic(_ direction: UInt8) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: root, salt: salt,
                info: Data("AirSIMVoiceKey/v1".utf8) + Data([direction]), outputByteCount: 32)
        }
        tx = traffic(1)
        rx = traffic(2)
        authenticated = true
    }

    func checkActive(_ mac: String?) throws {
        guard authenticated, let nonce = challenge else { throw VoiceError.invalid }
        try verify(mac, label: "T", nonce: nonce)
    }

    func seal(_ pcm: Data) throws -> Data {
        guard let tx, pcm.count == 320, sent <= Int64.max else { throw VoiceError.invalid }
        let sequence = bytes(sent)
        sent += 1
        let header = Data("ASV1".utf8) + Data([1]) + sequence
        let nonce = try AES.GCM.Nonce(data: bytes(UInt32(0)) + sequence)
        let box = try AES.GCM.seal(pcm, using: tx, nonce: nonce, authenticating: header)
        return header + box.ciphertext + box.tag
    }

    func open(_ frame: Data) throws -> Data {
        guard let rx, frame.count == 349, frame.starts(with: [65, 83, 86, 49, 2]) else { throw VoiceError.invalid }
        let sequence = frame.dropFirst(5).prefix(8)
        let counter = sequence.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard counter <= Int64.max, received.map({ $0 < counter }) ?? true else { throw VoiceError.invalid }
        let nonce = try AES.GCM.Nonce(data: bytes(UInt32(0)) + sequence)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: frame.dropFirst(13).prefix(320), tag: frame.suffix(16))
        let pcm = try AES.GCM.open(box, using: rx, authenticating: frame.prefix(13))
        received = counter
        return pcm
    }
}

struct CloudCallControlEnvelope: Codable, Equatable, Sendable {
    let action: String
    let callID: String
    let callUUID: String
    let generation: UInt64
    let commandID: String
    let traceID: String
    var agentID: String? // Local routing hint, excluded from CodingKeys.
    var voiceI: String?
    var voiceA: String?
    var voiceMAC: String?
    var earlyMediaVersion: Int? = 1
    var audioBufferVersion: Int? = nil
    var audioBufferMode: String? = nil
    var audioBufferMilliseconds: Int? = nil

    enum CodingKeys: String, CodingKey {
        case voiceI = "voice_i", voiceA = "voice_a", voiceMAC = "voice_mac"
        case earlyMediaVersion = "early_media_version"
        case audioBufferVersion = "audio_buffer_version"
        case audioBufferMode = "audio_buffer_mode"
        case audioBufferMilliseconds = "audio_buffer_ms"
        case action, generation
        case callID = "call_id"
        case callUUID = "call_uuid"
        case commandID = "command_id"
        case traceID = "trace_id"
    }
}

extension VoiceSession {
    func hello(_ envelope: CloudCallControlEnvelope) -> CloudCallControlEnvelope {
        var hello = envelope
        hello.voiceI = clientNonce.voiceEncoded
        return hello
    }

    func prove(_ envelope: CloudCallControlEnvelope, fields: [String: Any]) throws -> CloudCallControlEnvelope {
        var proof = envelope
        proof.voiceI = fields["voice_i"] as? String
        proof.voiceA = fields["voice_a"] as? String
        proof.voiceMAC = try answer(echo: proof.voiceI, server: proof.voiceA, mac: fields["voice_mac"] as? String)
        return proof
    }
}
