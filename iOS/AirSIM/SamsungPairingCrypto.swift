import CryptoKit
import Foundation

struct SamsungPairingSealedPayload {
    let shared: SharedSecret
    let clientPublicKey: Data
    let combined: Data
}

enum SamsungPairingCrypto {
    static func seal(
        registration: Data,
        serverPublicKey: Data,
        sessionID: String,
        code: String,
        privateKey privateKeyData: Data? = nil,
        nonce nonceData: Data? = nil
    ) throws -> SamsungPairingSealedPayload {
        let privateKey: Curve25519.KeyAgreement.PrivateKey
        if let privateKeyData {
            privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData)
        } else {
            privateKey = Curve25519.KeyAgreement.PrivateKey()
        }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPublicKey)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(sessionID.utf8),
            sharedInfo: Data("AirSIMPair/v1:\(code)".utf8),
            outputByteCount: 32
        )
        let box: AES.GCM.SealedBox
        if let nonceData {
            box = try AES.GCM.seal(
                registration,
                using: key,
                nonce: try AES.GCM.Nonce(data: nonceData),
                authenticating: Data(sessionID.utf8)
            )
        } else {
            box = try AES.GCM.seal(
                registration,
                using: key,
                authenticating: Data(sessionID.utf8)
            )
        }
        guard let combined = box.combined else {
            throw SamsungPairingError.invalidEncryptedPayload
        }
        return SamsungPairingSealedPayload(
            shared: shared,
            clientPublicKey: privateKey.publicKey.rawRepresentation,
            combined: combined
        )
    }
}

enum SamsungPairingError: LocalizedError {
    case invalidEncryptedPayload

    var errorDescription: String? {
        switch self {
        case .invalidEncryptedPayload:
            return "无法生成配对加密数据"
        }
    }
}

/// Personal pairing uses a 130-bit out-of-band secret. Never use the six-digit
/// compatibility KDF for a network claim, even after a failed v2 exchange.
enum PersonalPairing {
    static let alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    static func valid(_ code: String) -> Bool {
        code.utf8.count == 26 && code.allSatisfy { $0.isASCII && alphabet.contains($0) }
    }

    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func verify(_ proof: Data, code: String, session: String, server: Data, expires: Int64) -> Bool {
        let text = "AirSIM/pair/2/server/\(session)/\(encode(server))/\(expires)"
        return valid(code) && HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(text.utf8),
                                                           using: SymmetricKey(data: Data(code.utf8)))
    }

    static func derive(_ shared: SharedSecret, code: String, session: String, server: Data,
                       client: Data, purpose: String) -> SymmetricKey {
        let text = "AirSIM/pair/2/\(session)/\(encode(server))/\(encode(client))/\(purpose)"
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(code.utf8),
                                              sharedInfo: Data(text.utf8), outputByteCount: 32)
    }

    static func seal(_ registration: Data, code: String, session: String, server: Data) throws
        -> (payload: SamsungPairingSealedPayload, receiptKey: SymmetricKey) {
        guard valid(code) else { throw SamsungPairingError.invalidEncryptedPayload }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let client = key.publicKey.rawRepresentation
        let shared = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: server))
        let claim = derive(shared, code: code, session: session, server: server, client: client, purpose: "claim")
        let receipt = derive(shared, code: code, session: session, server: server, client: client, purpose: "receipt")
        guard let combined = try AES.GCM.seal(registration, using: claim, authenticating: Data(session.utf8)).combined
        else { throw SamsungPairingError.invalidEncryptedPayload }
        return (.init(shared: shared, clientPublicKey: client, combined: combined), receipt)
    }
}
