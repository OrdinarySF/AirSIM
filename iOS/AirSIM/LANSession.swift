import Foundation
import CryptoKit
import Network

enum LANError: LocalizedError {
    case authentication, invalidFrame
    var errorDescription: String? {
        "无法验证加密直连。请先更新两端并重新连接。若原配对密钥已丢失，请在安卓重新开启配对。"
    }
}

private func networkBytes(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

/// Single-use client handshake. A fresh X25519 public key doubles as a random
/// challenge. The wire proof never contains a stable device or pairing ID.
struct LANHandshake {
    private let key = Curve25519.KeyAgreement.PrivateKey()
    private let label: Data
    private let root: Data
    let hello: Data

    init(root: Data, purpose: String) throws {
        guard root.count >= 32 else { throw LANError.authentication }
        self.root = root
        label = Data("AirSIM/lan/1/\(purpose)/".utf8)
        let client = key.publicKey.rawRepresentation
        hello = client + Data(HMAC<SHA256>.authenticationCode(for: label + client, using: SymmetricKey(data: root)))
    }

    func finish(_ reply: Data) throws -> LANRecords {
        guard reply.count == 64 else { throw LANError.authentication }
        let server = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: reply.prefix(32))
        let shared = try key.sharedSecretFromKeyAgreement(with: server)
        let context = label + key.publicKey.rawRepresentation + server.rawRepresentation
        func derive(_ purpose: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: root,
                sharedInfo: context + Data(purpose.utf8), outputByteCount: 32)
        }
        // Verify the HKDF expansion as HMAC(PRK, info || 0x01).
        let prk = shared.withUnsafeBytes { SymmetricKey(data: HMAC<SHA256>.authenticationCode(
            for: Data($0), using: SymmetricKey(data: root))) }
        guard HMAC<SHA256>.isValidAuthenticationCode(reply.suffix(32),
              authenticating: context + Data("server\u{1}".utf8), using: prk) else { throw LANError.authentication }
        return LANRecords(outgoing: derive("up"), incoming: derive("down"))
    }
}

/// Confined to the PCM connection's serial queue or one HTTP exchange.
final class LANRecords {
    private final class Direction {
        let key: SymmetricKey
        private var next: UInt32 = 0
        init(_ key: SymmetricKey) { self.key = key }
        func nonce() throws -> AES.GCM.Nonce {
            guard next <= Int32.max else { throw LANError.invalidFrame }
            defer { next += 1 }
            return try AES.GCM.Nonce(data: Data(repeating: 0, count: 8) + networkBytes(next))
        }
    }

    private let output: Direction
    private let input: Direction
    private var pending = Data()

    init(outgoing: SymmetricKey, incoming: SymmetricKey) {
        output = Direction(outgoing)
        input = Direction(incoming)
    }

    func seal(_ data: Data) throws -> Data {
        guard !data.isEmpty, let size = UInt32(exactly: data.count) else { throw LANError.invalidFrame }
        let box = try AES.GCM.seal(data, using: output.key, nonce: output.nonce(), authenticating: networkBytes(size))
        return box.ciphertext + box.tag
    }

    func open(_ body: Data) throws -> Data {
        guard body.count > 16, let size = UInt32(exactly: body.count - 16) else { throw LANError.invalidFrame }
        let box = try AES.GCM.SealedBox(nonce: input.nonce(), ciphertext: body.dropLast(16), tag: body.suffix(16))
        return try AES.GCM.open(box, using: input.key, authenticating: networkBytes(size))
    }

    func frame(_ bytes: Data) throws -> Data {
        guard (1...16384).contains(bytes.count) else { throw LANError.invalidFrame }
        return Data([UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)]) + (try seal(bytes))
    }

    func receive(_ bytes: Data) throws -> Data {
        pending.append(bytes)
        var clear = Data()
        while pending.count >= 2 {
            let n = pending.prefix(2).reduce(0) { $0 * 256 + Int($1) }
            guard (1...16384).contains(n) else { throw LANError.invalidFrame }
            guard pending.count >= n + 18 else { break }
            clear.append(try open(pending.dropFirst(2).prefix(n + 16)))
            pending.removeFirst(n + 18)
        }
        return clear
    }
}

enum LANControl {
    /// Keep HTTPS proxies and system routing, hide method, path, all headers and
    /// response status inside the authenticated exchange. Never replay a POST.
    static func send(_ request: URLRequest, root: Data, watch: Bool = false,
                     exchange: (URLRequest) async throws -> Data) async throws -> (Int, Data) {
        guard let url = request.url, var target = URLComponents(url: url, resolvingAgainstBaseURL: false),
              target.user == nil, target.password == nil, request.httpBodyStream == nil else {
            throw LANError.invalidFrame
        }
        let method = request.httpMethod ?? "GET"
        let path = url.path + (url.query.map { "?" + $0 } ?? "")
        let body = request.httpBody ?? Data()
        var fields = ["\(method) \(path) HTTP/1.1"]
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            if name.lowercased() != "content-length" { fields.append("\(name): \(value)") }
        }
        guard body.count <= 32768, !fields.contains(where: { $0.contains("\r") || $0.contains("\n") }) else {
            throw LANError.invalidFrame
        }
        fields.append("Content-Length: \(body.count)\r\n\r\n")
        let header = Data(fields.joined(separator: "\r\n").utf8)
        guard header.count <= 8192 else { throw LANError.invalidFrame }
        target.path = "/lan/v1"
        target.query = nil
        target.fragment = nil
        guard let outer = target.url else { throw LANError.invalidFrame }
        let start = ProcessInfo.processInfo.systemUptime
        func post(_ payload: Data) async throws -> Data {
            try Task.checkCancellation()
            let left = request.timeoutInterval - (ProcessInfo.processInfo.systemUptime - start)
            guard left > 0 else { throw URLError(.timedOut) }
            var envelope = URLRequest(url: outer, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: left)
            envelope.httpMethod = "POST"
            envelope.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            envelope.httpBody = payload
            return try await exchange(envelope)
        }
        let handshake = try LANHandshake(root: root, purpose: watch ? "watch" : "control")
        let reply = try await post(handshake.hello)
        let session = try handshake.finish(reply)
        let response = try await post(reply.prefix(32) + session.seal(header + body))
        let clear = try session.open(response)
        guard clear.count >= 4 else { throw LANError.invalidFrame }
        let status = clear.prefix(4).reduce(0) { $0 * 256 + Int($1) }
        guard (100...599).contains(status) else { throw LANError.invalidFrame }
        return (status, Data(clear.dropFirst(4)))
    }
}

enum LANMedia {
    /// The ready marker is its own protected record. Read precisely its size so
    /// pipelined audio remains in TCP until the call-owner check completes.
    static func start(_ connection: NWConnection, root: Data, purpose: String, preface: Data,
                      completion: @escaping (LANRecords?) -> Void) {
        guard let handshake = try? LANHandshake(root: root, purpose: purpose) else { completion(nil); return }
        connection.send(content: handshake.hello, completion: .contentProcessed { error in
            guard error == nil else { completion(nil); return }
            connection.receive(minimumIncompleteLength: 64, maximumLength: 64) { reply, _, closed, error in
                guard error == nil, !closed, let reply, let records = try? handshake.finish(reply),
                      let sealed = try? records.frame(preface) else { completion(nil); return }
                connection.send(content: sealed, completion: .contentProcessed { error in
                    guard error == nil else { completion(nil); return }
                    connection.receive(minimumIncompleteLength: 29, maximumLength: 29) { data, _, closed, error in
                        guard error == nil, !closed, let data,
                              (try? records.receive(data)) == Data("AIRSIMREADY".utf8) else { completion(nil); return }
                        completion(records)
                    }
                })
            }
        })
    }
}

enum LANDiscovery {
    private static let domain = Data("AirSIM/lan/discovery/1".utf8)
    static func endpoints(_ encoded: String, root: Data) throws -> [(String, UInt16, UInt16)?] {
        let padded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
        guard encoded.utf8.count == 70, let box = Data(base64Encoded: padded) else { throw LANError.invalidFrame }
        let key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: domain, using: SymmetricKey(data: root)))
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key, authenticating: domain)
        guard clear.count == 24 else { throw LANError.invalidFrame }
        return stride(from: 0, to: 24, by: 8).map { i in
            let host = clear[i..<(i + 4)].map(String.init).joined(separator: ".")
            let control = UInt16(clear[i+4]) * 256 + UInt16(clear[i+5])
            let pcm = UInt16(clear[i+6]) * 256 + UInt16(clear[i+7])
            return control == 0 ? nil : (host, control, pcm)
        }
    }
}
