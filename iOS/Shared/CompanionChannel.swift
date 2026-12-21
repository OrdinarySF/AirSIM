import Foundation
import CryptoKit
import Security

/// One system-paired Watch and one installed iPhone app. A failed/locked read
/// is never treated as an empty keychain. Only a live WCSession RPC may enroll.
protocol CompanionVault {
    func read() throws -> Data?
    func write(_ data: Data?) throws
}

struct CompanionKeychain: CompanionVault {
    private let query: [String: Any]
    init(account: String = "active") {
        query = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "AirSIM.companion.channel.v1",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    func read() throws -> Data? {
        var match = query
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        let result = SecItemCopyMatching(match as CFDictionary, &raw)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let value = raw as? Data else { throw CompanionFailure.locked }
        return value
    }

    func write(_ data: Data?) throws {
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CompanionFailure.locked }
            return
        }
        let values: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let entry = query.merging(values) { _, new in new }
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw CompanionFailure.locked }
        } else if status != errSecSuccess { throw CompanionFailure.locked }
    }

    /// WCSession supplies a directory per selected Watch on iOS. On watchOS
    /// this marker lives in application support. No key is written there.
    static func installation(in directory: URL) throws -> UUID {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var file = directory.appendingPathComponent("companion-installation-v1")
        do {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard let value = UUID(uuidString: text) else { throw CompanionFailure.locked }
            return value
        } catch CocoaError.fileReadNoSuchFile {
            // Do not replace an inaccessible marker during locked startup.
        }
        let value = UUID()
        try Data(value.uuidString.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try file.setResourceValues(flags)
        return value
    }
}

enum CompanionFailure: LocalizedError {
    case locked, unavailable, rejected
    var errorDescription: String? {
        switch self {
        case .locked: return "请先解锁两台设备，再打开配套应用"
        case .unavailable: return "请更新并打开两端应用，等待建立加密连接"
        case .rejected: return "未能验证伴侣消息，请检查两端连接"
        }
    }
}

/// Main-actor serialization includes replay reservation and key replacement.
/// A fresh ephemeral agreement is confirmed by both parties before replacement.
/// A valid resumption proof retains the previous root and queued messages.
@MainActor
final class CompanionChannel {
    typealias Message = [String: Any]
    enum Role: String { case phone, watch }
    enum Lane: String {
        case request, reply, mirror, update, endBackup
        var sender: Role {
            switch self {
            case .request, .update, .endBackup: return .watch
            case .reply, .mirror: return .phone
            }
        }
    }
    struct Packet {
        let wire: Message
        let reference: Data
        let binding: Data
    }
    struct Opened {
        let payload: Message
        let reference: Data
        let binding: Data
    }
    private struct State: Codable {
        let scope: UUID
        let root: Data
        var outgoing: UInt64 = 0
        var newest: UInt64 = 0
        var received: [UInt64] = []
        var lastRegistration: UInt64 = 0
        var operations: [String: TimeInterval] = [:]

        var binding: Data { Data(SHA256.hash(data: root)) }

        mutating func reserve(_ sequence: UInt64, message: Message, now: TimeInterval) throws {
            guard sequence > 0, sequence > newest || newest - sequence < 128,
                  !received.contains(sequence) else { throw CompanionFailure.rejected }
            newest = max(newest, sequence)
            received.removeAll { newest - $0 >= 128 }
            received.append(sequence)
            if message["event"] as? String == "watch_voip_registration" {
                guard sequence > lastRegistration else { throw CompanionFailure.rejected }
                lastRegistration = sequence
            }
            // Also protect separately sealed duplicate submissions. Explicit end
            // retries rely on the existing UUID-scoped hangup/receipt state machine.
            guard let action = message["action"] as? String else { return }
            let field: String
            switch action {
            case "dial", "watch_sms_reply_send": field = "request_id"
            case "answer", "watch_local_answer": field = "call_uuid"
            default: return
            }
            guard let raw = message[field] as? String, let id = UUID(uuidString: raw) else {
                throw CompanionFailure.rejected
            }
            let tag = Data(SHA256.hash(data: Data((action + id.uuidString).utf8))).base64EncodedString()
            operations = operations.filter { $0.value > now }
            guard operations.count < 64, operations[tag] == nil else { throw CompanionFailure.rejected }
            operations[tag] = now + 120
        }
    }

    private struct Pending {
        let root: Data
        let context: Data
        let deadline: TimeInterval
        let resume: Bool
    }
    private var pending: Pending?
    private var initiator: Curve25519.KeyAgreement.PrivateKey?
    private var scope: UUID?
    private var state: State?
    private let vault: CompanionVault
    private let role: Role
    private let now: () -> TimeInterval
    private let uptime: () -> TimeInterval
    private var deadline: TimeInterval = 0
    private static let version = "AirSIM/WC/1/"
    static let box = "wc1"

    init(_ role: Role, vault: CompanionVault = CompanionKeychain(),
         now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.role = role
        self.vault = vault
        self.now = now
        self.uptime = uptime
    }

    var binding: Data? { state?.binding }
    var isActive: Bool { scope != nil }

    func activate(_ installation: UUID) throws {
        guard scope != installation else { return }
        suspend()
        if let data = try vault.read() {
            let saved = try PropertyListDecoder().decode(State.self, from: data)
            guard saved.root.count == 32 else { throw CompanionFailure.locked }
            if saved.scope == installation { state = saved }
            else { try vault.write(nil) }
        }
        scope = installation
    }

    func suspend() {
        scope = nil
        pending = nil
        initiator = nil
        state = nil
    }

    func revoke() throws {
        suspend()
        try vault.write(nil)
    }

    private func save(_ next: State) throws {
        try vault.write(PropertyListEncoder().encode(next))
        state = next
    }

    private func proof(_ key: Data, _ label: String, _ context: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data((Self.version + label).utf8) + context,
                                             using: SymmetricKey(data: key)))
    }

    private func verify(_ tag: Data, _ key: Data, _ label: String, _ context: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data((Self.version + label).utf8) + context,
                                              using: SymmetricKey(data: key))
    }

    private func derive(_ secret: Curve25519.KeyAgreement.PrivateKey, peer: Data, context: Data) throws -> Data {
        let shared = try secret.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peer))
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: context,
            sharedInfo: Data((Self.version + "pair").utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    /// No identifier, long-term secret or business payload accompanies bootstrap.
    func offer(rotate: Bool = false) throws -> Message {
        guard role == .watch, isActive else { throw CompanionFailure.unavailable }
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let pub = privateKey.publicKey.rawRepresentation
        initiator = privateKey
        deadline = uptime() + 15
        pending = nil
        var bytes = pub
        if !rotate, let state { bytes.append(proof(state.root, "resume", pub)) }
        return ["wc1-offer": bytes]
    }

    private func challenge(_ offer: Data) throws -> Message {
        guard offer.count == 32 || offer.count == 64 else { throw CompanionFailure.rejected }
        let watch = Data(offer.prefix(32))
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let pub = phone.publicKey.rawRepresentation
        let resume = offer.count == 64 && state.map { verify(Data(offer.suffix(32)), $0.root, "resume", watch) } == true
        let header = pub + Data([resume ? 1 : 0])
        let context = watch + header
        let root: Data
        if resume, let state { root = state.root }
        else { root = try derive(phone, peer: watch, context: context) }
        pending = Pending(root: root, context: context, deadline: uptime() + 15, resume: resume)
        return ["wc1-challenge": header + proof(root, "phone", context)]
    }

    func confirm(_ reply: Message) throws -> Message {
        guard role == .watch, let privateKey = initiator, uptime() < deadline,
              reply.count == 1, let bytes = reply["wc1-challenge"] as? Data,
              bytes.count == 65, bytes[32] <= 1 else { throw CompanionFailure.rejected }
        initiator = nil
        let context = privateKey.publicKey.rawRepresentation + bytes.prefix(33)
        let resume = bytes[32] == 1
        let root: Data
        if resume {
            guard let state else { throw CompanionFailure.rejected }
            root = state.root
        } else { root = try derive(privateKey, peer: Data(bytes.prefix(32)), context: context) }
        guard verify(Data(bytes.suffix(32)), root, "phone", context) else { throw CompanionFailure.rejected }
        pending = Pending(root: root, context: context, deadline: deadline, resume: resume)
        return ["wc1-confirm": proof(root, "watch", context)]
    }

    private func commit(_ tag: Data, label: String) throws -> Pending {
        guard let next = pending, let scope, uptime() < next.deadline,
              verify(tag, next.root, label, next.context) else { throw CompanionFailure.rejected }
        pending = nil
        if !next.resume { try save(State(scope: scope, root: next.root)) }
        return next
    }

    /// Only called for interactive messages from the active system-selected Watch.
    func enrollmentReply(_ wire: Message) throws -> Message? {
        guard role == .phone, isActive, wire.count == 1 else { throw CompanionFailure.unavailable }
        if let offer = wire["wc1-offer"] as? Data { return try challenge(offer) }
        if let tag = wire["wc1-confirm"] as? Data {
            let next = try commit(tag, label: "watch")
            return ["wc1-ready": proof(next.root, "ready", next.context)]
        }
        return nil
    }

    func finish(_ reply: Message) throws {
        guard role == .watch, reply.count == 1, let tag = reply["wc1-ready"] as? Data else {
            throw CompanionFailure.rejected
        }
        _ = try commit(tag, label: "ready")
    }

    private func context(_ lane: Lane, replyingTo: Data?) throws -> Data {
        guard lane == .reply ? replyingTo?.count == 32 : replyingTo == nil else { throw CompanionFailure.rejected }
        return Data((Self.version + lane.sender.rawValue + "/" + lane.rawValue).utf8) + (replyingTo ?? Data())
    }

    private func key(_ state: State, salt: Data, context: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: state.root), salt: salt,
                                info: context, outputByteCount: 32)
    }

    func seal(_ payload: Message, lane: Lane, replyingTo: Data? = nil) throws -> Packet {
        guard lane.sender == role, var next = state, next.outgoing < Int64.max else {
            throw CompanionFailure.unavailable
        }
        let info = try context(lane, replyingTo: replyingTo)
        next.outgoing += 1
        let content: Message = ["s": next.outgoing, "t": now(), "p": payload]
        let clear = try PropertyListSerialization.data(fromPropertyList: content, format: .binary, options: 0)
        guard clear.count <= 48_000 else { throw CompanionFailure.rejected }
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let sealed = try AES.GCM.seal(clear, using: key(next, salt: salt, context: info), authenticating: info)
        guard let body = sealed.combined else { throw CompanionFailure.rejected }
        try save(next)
        return Packet(wire: [Self.box: salt + body], reference: salt, binding: next.binding)
    }

    func open(_ wire: Message, lane: Lane, replyingTo: Data? = nil) throws -> Opened {
        guard lane.sender != role, var next = state, wire.count == 1,
              let bytes = wire[Self.box] as? Data, (61...48_060).contains(bytes.count) else {
            throw CompanionFailure.rejected
        }
        let info = try context(lane, replyingTo: replyingTo)
        let salt = Data(bytes.prefix(32))
        let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(32))
        let clear = try AES.GCM.open(box, using: key(next, salt: salt, context: info), authenticating: info)
        let time = now()
        guard let value = try PropertyListSerialization.propertyList(from: clear, format: nil) as? Message,
              let issued = value["t"] as? Double, let sequence = value["s"] as? UInt64,
              let payload = value["p"] as? Message, issued.isFinite, issued <= time + 5 else {
            throw CompanionFailure.rejected
        }
        let ttl: Double
        switch lane {
        case .request: ttl = 20
        case .reply: ttl = 30
        case .endBackup: ttl = 90
        case .update: ttl = payload["event"] as? String == "watch_voip_registration" ? 86400 : 90
        case .mirror: ttl = payload["phase"] as? String == "ended" ? 86400 : 90
        }
        guard time - issued <= ttl else { throw CompanionFailure.rejected }
        try next.reserve(sequence, message: payload, now: time)
        // Persist before an operation can reach the dialer or SMS dispatcher.
        try save(next)
        return Opened(payload: payload, reference: salt, binding: next.binding)
    }
}

#if os(iOS) || os(watchOS)
import WatchConnectivity

extension WCSession {
    /// An earlier installation may still have unsealed state waiting in the OS queue.
    /// Never read it as a business message. Already delivered copies cannot be recalled.
    func removeLegacyCompanionTransfers() {
        for transfer in outstandingUserInfoTransfers where transfer.userInfo["wc1"] == nil { transfer.cancel() }
        if !applicationContext.isEmpty, applicationContext["wc1"] == nil {
            try? updateApplicationContext([:])
        }
    }
}
#endif
