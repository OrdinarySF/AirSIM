import Foundation
import CryptoKit
import Network
#if canImport(AirSIM)
@testable import AirSIM
#endif

/// Loopback responder shared by the PCM recovery and Watch transport fixtures.
enum LANPeer {
    static func accept(_ peer: NWConnection, root: Data, completion: @escaping (Data, LANRecords) -> Void) {
        peer.receive(minimumIncompleteLength: 64, maximumLength: 64) { bytes, _, _, _ in
            guard let bytes, bytes.count == 64 else { return }
            let client = Data(bytes.prefix(32))
            let labels = ["pcm", "watch-pcm", "companion"].map { Data("AirSIM/lan/1/\($0)/".utf8) }
            guard let label = labels.first(where: { HMAC<SHA256>.isValidAuthenticationCode(
                bytes.suffix(32), authenticating: $0 + client, using: SymmetricKey(data: root)) }) else { return }
            let server = Curve25519.KeyAgreement.PrivateKey()
            let shared = try! server.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: client))
            let context = label + client + server.publicKey.rawRepresentation
            func derive(_ label: String) -> SymmetricKey {
                shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: root,
                    sharedInfo: context + Data(label.utf8), outputByteCount: 32)
            }
            let records = LANRecords(outgoing: derive("down"), incoming: derive("up"))
            let reply = server.publicKey.rawRepresentation + derive("server").withUnsafeBytes { Data($0) }
            peer.send(content: reply, completion: .contentProcessed { _ in })
            func read() {
                peer.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, _, _ in
                    guard let chunk, let clear = try? records.receive(chunk) else { return }
                    if clear.isEmpty { read() } else { completion(clear, records) }
                }
            }
            read()
        }
    }
}
