import Foundation
import CryptoKit

/// The shared extension can use this codec with its inbox key. It never gets the voice root.
struct CloudBox {
    enum Failure: Error { case invalid }
    private let root: SymmetricKey
    private let context: Data

    private static func field(_ value: String) -> Data {
        withUnsafeBytes(of: UInt32(value.utf8.count).bigEndian) { Data($0) } + Data(value.utf8)
    }

    init(root: SymmetricKey, device: String, agent: String) throws {
        guard root.bitCount == 256, !device.isEmpty, !agent.isEmpty else { throw Failure.invalid }
        self.root = root
        context = Data("AirSIM/Cloud/v1".utf8) + Self.field(device) + Self.field(agent)
    }

    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func digest(_ value: String) -> String {
        encode(Data(SHA256.hash(data: Data(value.utf8))))
    }

    func alias(_ purpose: String, _ id: String = "") -> String {
        let data = Data("AirSIM/Alias/v1".utf8) + context + Self.field(purpose) + Self.field(id)
        return Self.encode(Data(HMAC<SHA256>.authenticationCode(for: data, using: root)))
    }

    func seal(_ purpose: String, _ id: String, _ value: [String: Any],
              time: Int64 = Int64(Date().timeIntervalSince1970)) throws -> String {
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let info = context + Self.field(purpose) + Self.field(id)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: root, salt: salt, info: info, outputByteCount: 32)
        var data = try JSONSerialization.data(withJSONObject: ["t": time, "v": value], options: [.withoutEscapingSlashes])
        guard data.count <= 32768 else { throw Failure.invalid }
        data.append(Data(repeating: 32, count: (512 - data.count % 512) % 512))
        guard let box = try AES.GCM.seal(data, using: key, authenticating: info).combined else { throw Failure.invalid }
        return Self.encode(salt + box)
    }

    func open(_ purpose: String, _ id: String, _ box: String, age: Int64,
              now: Int64 = Int64(Date().timeIntervalSince1970)) throws -> [String: Any] {
        guard box.utf8.count <= 44000 else { throw Failure.invalid }
        let text = box.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: text + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)),
              data.count > 60, Self.encode(data) == box else { throw Failure.invalid }
        let info = context + Self.field(purpose) + Self.field(id)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: root, salt: data.prefix(32), info: info, outputByteCount: 32)
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(32)), using: key, authenticating: info)
        guard let message = try JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let time = message["t"] as? Int64, time >= now - age, time <= now + 30,
              let value = message["v"] as? [String: Any] else { throw Failure.invalid }
        return value
    }
}
