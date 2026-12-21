import Foundation
import CryptoKit
import Darwin

enum Failure: Error { case eof, check }
func check(_ result: @autoclosure () throws -> Bool, _ line: Int = #line) throws {
    guard try result() else { print("Failed check at line", line); throw Failure.check }
}
func reject(_ op: () throws -> Void, _ line: Int = #line) throws {
    do { try op() } catch { return }
    print("Unexpected acceptance at line", line)
    throw Failure.check
}
func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
func bytes(_ value: String) -> Data { Data(value.utf8) }
func decoded(_ value: String) -> Data {
    let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))!
}
func mac(_ root: Data, _ text: String) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: bytes(text), using: SymmetricKey(data: root)))
}
let root = Data(repeating: 0, count: 32)
func signed(_ method: String, _ path: String, _ body: Data, key: Data = root) -> (String, String, String) {
    let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    let now = String(Int(Date().timeIntervalSince1970)), nonce = UUID().uuidString
    let canonical = [method, path, digest, now, nonce].joined(separator: "\n")
    return (now, nonce, PersonalPairing.encode(mac(key, canonical)))
}

// Synthetic wire tap on both directions of each loopback socket. Keep all bytes in memory.
final class Wire {
    let fd: Int32
    var sent = Data(), received = Data()
    init(_ port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try check(status == 0)
    }
    deinit { close(fd) }
    func put(_ data: Data) throws {
        sent.append(data)
        try data.withUnsafeBytes { raw in
            var cursor = 0
            while cursor < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: cursor), raw.count - cursor)
                guard n > 0 else { throw Failure.eof }
                cursor += n
            }
        }
    }
    func read(_ count: Int? = nil) throws -> Data {
        var result = Data()
        var b = [UInt8](repeating: 0, count: 8192)
        while count == nil || result.count < count! {
            let n = Darwin.read(fd, &b, min(8192, (count ?? Int.max) - result.count))
            if n < 0 && errno != ECONNRESET { throw Failure.eof }
            if n <= 0 { if count != nil { throw Failure.eof }; break }
            received.append(contentsOf: b.prefix(n))
            result.append(contentsOf: b.prefix(n))
        }
        return result
    }
    func scan(_ extra: [String] = []) throws {
        for marker in ["secret-", "/api/", "/v1/health", "X-AirSIM-", "AIRSIM", "sim_account", "subscription",
                       "device_secret", "alert_token", "identity_proof", "authentication_failed",
                       "request_id", "delivery_id", "after=", "call_id", "digit", "local_mode", "cloud_enabled",
                       "phone_number", "secret-slot", "sim_slots", "secret-instance", "device_name"] + extra {
            try check(sent.range(of: bytes(marker)) == nil && received.range(of: bytes(marker)) == nil)
        }
    }
}

final class Host {
    let process = Process(), input = Pipe(), output = Pipe()
    var http = 0, pcm = 0
    init() throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["java", "-cp", CommandLine.arguments[1], "com.airsim.phonecontrol.Gateway"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
        let ports = try command().split(separator: " ")
        http = Int(ports[0])!
        pcm = Int(ports[1])!
    }
    deinit { input.fileHandleForWriting.closeFile(); process.waitUntilExit() }
    func command(_ action: String? = nil) throws -> String {
        if let action { input.fileHandleForWriting.write(bytes(action + "\n")) }
        var result = Data()
        while true {
            let c = output.fileHandleForReading.readData(ofLength: 1)
            guard !c.isEmpty else { throw Failure.eof }
            if c[0] == 10 { return text(result) }
            result.append(c)
        }
    }
    func exchange(_ payload: Data) throws -> Data {
        let wire = try Wire(http)
        let header = bytes("POST /lan/v1 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/octet-stream\r\nContent-Length: \(payload.count)\r\n\r\n")
        try wire.put(header + payload)
        let reply = try wire.read()
        try wire.scan()
        guard reply.starts(with: bytes("HTTP/1.1 200")), let separator = reply.range(of: bytes("\r\n\r\n"))
        else { throw Failure.eof }
        return Data(reply[separator.upperBound...])
    }
}

func pairing(_ host: Host) throws {
    let parts = try host.command("pair").split(separator: " ").map(String.init)
    let code = parts[0], id = parts[1], server = decoded(parts[2]), expires = Int64(parts[3])!, proof = decoded(parts[4])
    try check(PersonalPairing.verify(proof, code: code, session: id, server: server, expires: expires))
    try check(!PersonalPairing.verify(proof, code: code, session: id, server: root, expires: expires))
    try check(!PersonalPairing.verify(proof, code: "123456", session: id, server: server, expires: expires))
    let (payload, receipt) = try PersonalPairing.seal(bytes("secret-registration"), code: code, session: id, server: server)
    let claim = "claim " + PersonalPairing.encode(payload.clientPublicKey) + " " + PersonalPairing.encode(payload.combined)
    try check(try host.command(claim + "A") == "denied")
    let answer = try host.command(claim)
    try check(!claim.contains(code) && !claim.contains("secret-") && !answer.contains("secret-"))
    try check(try AES.GCM.open(.init(combined: decoded(answer)), using: receipt, authenticating: bytes(id)) == bytes("secret-response"))
    try check(try host.command(claim) == "denied")
    for ip in ["192.168.3.5", "10.20.3.4"] {
        let box = try host.command("discovery " + ip)
        let routes = try LANDiscovery.endpoints(box, root: root)
        try check(routes[0]?.0 == ip && routes[0]?.1 == UInt16(host.http) && routes[0]?.2 == UInt16(host.pcm) && routes[2]?.0 == "100.64.5.6")
        try check(!box.contains(ip))
        try reject { _ = try LANDiscovery.endpoints(box, root: Data(repeating: 1, count: 32)) }
    }
    print("Pair v2 + encrypted discovery: proof, modified claim, receipt, replay, address change passed")
}

func control(_ host: Host) async throws -> Data {
    let cases = ["/v1/health","/api/health","/api/events?after=77&timeout_ms=500","/api/calls/events?after=42",
        "/api/sms", "/api/sms/status", "/api/sms/send", "/api/sms/send", "/api/sms/ack", "/api/sms/refresh",
        "/api/calls/status","/api/calls/history/ack","/api/calls/dtmf","/api/push/register","/api/push/mode",
        "/api/push/status", "/api/calls/resolve?fail=1", "/api/contacts?name=secret-contact"]
    var last = Data()
    for (n, path) in cases.enumerated() {
        let post = path.contains("send") || path.contains("/ack") || path.contains("refresh") || path.contains("dtmf") ||
            path.contains("register") || path.contains("mode") || path.contains("resolve")
        let method = post ? "POST" : "GET"
        let body = post ? bytes("""
        {"request_id":"secret-id-\(n)","phone":"secret-number","message":"secret-\(n == 6 ? "new" : "reply")","sim_account":"secret-sim","slot":0,"subscription":7,"ids":["secret-delivery"],"digit":"9","device_secret":"secret-device","alert_token":"secret-token","enabled":true}
        """) : Data()
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(host.http)" + path)!)
        request.httpMethod = method
        if post { request.httpBody = body }
        let (stamp, nonce, signature) = signed(method, path, body)
        for (name,value) in ["Timestamp":stamp, "Nonce":nonce, "Signature":signature, "Version":"1"] {
            request.setValue(value, forHTTPHeaderField: "X-AirSIM-VoWLAN-" + name)
        }
        request.setValue("secret-trace", forHTTPHeaderField: "X-AirSIM-Trace-ID")
        var calls = 0
        let reply = try await LANControl.send(request, root: root) { envelope in
            calls += 1
            try check(envelope.url?.path == "/lan/v1" && envelope.url?.query == nil &&
                envelope.value(forHTTPHeaderField: "X-AirSIM-Trace-ID") == nil && envelope.httpMethod == "POST")
            last = envelope.httpBody!
            return try host.exchange(last)
        }
        try check(calls == 2)
        if path == "/v1/health" {
            try check(reply.0 == 200 && text(reply.1).contains("secret-number") && text(reply.1).contains("secret-slot"))
        } else if path == "/api/push/mode" {
            try check(reply.0 == 200 && text(reply.1) == #"{"cloud_enabled":true}"#)
        } else if path.contains("contacts") { try check(reply.0 == 404) }
        else {
            try check(reply.0 == (path.contains("fail") ? 409 : 200))
            try check(text(reply.1) == "secret-response|\(method)|\(path)|" + (post ? text(body) : "null"))
        }
        try reject { _ = try host.exchange(last) }
    }
    for attack in ["request", "response", "plaintext"] {
        var query = URLRequest(url: URL(string: "http://127.0.0.1:\(host.http)/api/sms/send")!)
        query.httpMethod = "POST"
        query.httpBody = bytes("secret-unauthorized")
        var count = 0
        do {
            _ = try await LANControl.send(query, root: root) { envelope in
                count += 1
                var payload = envelope.httpBody!
                if count == 1 { return try host.exchange(payload) }
                if attack == "plaintext" { return bytes("HTTP/1.1 200 OK") }
                if attack == "request" { payload[32] ^= 1 }
                var answer = try host.exchange(payload)
                if attack == "response" { answer[0] ^= 1 }
                return answer
            }
            throw Failure.check
        } catch Failure.check { throw Failure.check }
        catch { try check(count == 2) }
    }
    try check(try host.command("count") == "2")
    print("Personal control gateway: \(cases.count) bidirectional HTTP exchanges scanned, errors and replay rejected, two distinct sends dispatched once each")
    return last
}

func watchControl(_ host: Host) async throws {
    let key = mac(root,"AirSIM/watch-call-only/v2")
    let body = bytes(#"{"agent_id":"wrong-secret-agent","call_id":"secret-call","generation":2}"#)
    for path in ["/api/watch/status", "/api/watch/answer", "/api/watch/hangup", "/api/sms/send"] {
        let (stamp, nonce, signature) = signed("POST", path, body, key: key)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(host.http)" + path)!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("2", forHTTPHeaderField: "X-AirSIM-Watch-Control")
        for (name,value) in ["Timestamp":stamp, "Nonce":nonce, "Signature":signature, "Version":"1"] {
            request.setValue(value, forHTTPHeaderField: "X-AirSIM-VoWLAN-" + name)
        }
        let (status, response) = try await LANControl.send(request, root: key, watch: true) {
            try host.exchange($0.httpBody!)
        }
        if path.contains("/sms/") { try check(status == 502); continue }
        try check(status == 409)
        let result = try JSONDecoder().decode([String:String].self, from: response)
        let payload = result["payload"]!
        try check(text(decoded(payload)).contains("secret-call"))
        try check(result["proof"] == PersonalPairing.encode(mac(key, "watch-response-v2\n\(nonce)\n409\n\(payload)")))
    }
    try check(try host.command("count") == "2")
    print("Watch encrypted status/answer/hangup: stale calls denied, receipts verified, SMS access denied")
}

func media(_ host: Host, purpose: String = "pcm", defect: String = "") throws {
    try check(try host.command("idle") == "true")
    let wire = try Wire(host.pcm)
    var key = root
    var path = "/v2/pcm/call"
    var binding = bytes("secret-agent\nsecret-call\nsecret-instance")
    var prefix = "AIRSIMVWL2"
    var grant = ""
    if purpose == "watch-pcm" {
        grant = try host.command("grant")
        key = mac(mac(root, "AirSIM/watch-call-only/v2"), "watch-media-v2\n" + grant)
    } else if purpose == "companion" {
        prefix = "AIRSIMVWL1"
        key = mac(root, "AirSIM/watch-handoff/1/secret-instance")
        binding = Data()
        path = "/v1/pcm"
    } else if defect == "early" {
        binding = decoded(try host.command("early"))
        path = "/v1/pcm/early-media"
        prefix = "AIRSIMEM1"
    }
    let hello = try LANHandshake(root: key, purpose: purpose)
    try wire.put(hello.hello)
    let session = try hello.finish(wire.read(64))
    let (stamp, nonce, sig) = signed("PCM", path, binding, key: key)
    var preface = "\(prefix) \(stamp) \(nonce) \(sig)" + (binding.isEmpty ? "" : " " + binding.base64EncodedString()) + "\n"
    if !grant.isEmpty {
        let auth = PersonalPairing.encode(mac(key, "watch-pcm-v2\n\(grant)\n\(stamp)\n\(nonce)"))
        preface = "AIRSIMWATCH2 \(grant) \(stamp) \(nonce) \(auth)\n"
    }
    try wire.put(session.frame(bytes(preface)))
    try check(try session.receive(wire.read(29)) == bytes("AIRSIMREADY"))
    let block = bytes(String(repeating: "secret-audio-123", count: 20))
    if defect == "early" {
        try check(try session.receive(wire.read(30)) == bytes("secret-early"))
        try wire.put(session.frame(block))
        try check(try wire.read().isEmpty)
        _ = try host.command("active")
    } else if defect.isEmpty {
        let start = Date()
        for _ in 0..<150 {
            try wire.put(session.frame(block))
            let chunk = try wire.read(block.count + 18)
            try check(try session.receive(chunk.prefix(3)).isEmpty)
            try check(try session.receive(chunk.dropFirst(3)) == block)
        }
        let elapsed = Date().timeIntervalSince(start)
        try check(elapsed < 3)
        print("\(purpose) 150 x 20 ms duplex via authenticated IPC: \(Int(elapsed*1000)) ms mock loopback")
    } else {
        var first = try session.frame(block)
        let second = try session.frame(block)
        switch defect {
        case "forge": first[5] ^= 1; try wire.put(first)
        case "drop": try wire.put(second)
        case "reorder": try wire.put(second + first)
        case "duplicate":
            try wire.put(first)
            try check(try session.receive(wire.read(block.count+18)) == block)
            try wire.put(first)
        case "revoke": _ = try host.command("revoked")
        default: throw Failure.check
        }
        try check(try wire.read().isEmpty)
    }
    try wire.scan([nonce, sig, binding.base64EncodedString(),grant].filter { !$0.isEmpty })
}

@main enum Run {
    static func main() async throws {
        signal(SIGPIPE, SIG_IGN)
        let host = try Host()
        try pairing(host)
        _ = try await control(host)
        try await watchControl(host)
        let raw = try Wire(host.http)
        try raw.put(bytes("GET /v1/health HTTP/1.1\r\nContent-Length: 0\r\n\r\n"))
        try check(try raw.read().isEmpty)
        let old = try Wire(host.pcm)
        try old.put(bytes("AIRSIMVWL1 " + String(repeating: "x", count: 80) + "\n"))
        try check(try old.read().isEmpty)
        for key in [Data(repeating: 1, count: 32), mac(root,"AirSIM/watch-call-only/v2"),
                    mac(root,"AirSIM/watch-handoff/1/secret-instance")] {
            try reject { _ = try host.exchange(LANHandshake(root: key, purpose: "control").hello) }
        }
        let hello = try LANHandshake(root: root, purpose: "control")
        let reply = try host.exchange(hello.hello)
        var forged = reply
        forged[48] ^= 1
        try reject { _ = try hello.finish(forged) }
        let session = try hello.finish(reply)
        let request = try reply.prefix(32) + session.seal(bytes("secret-command"))
        for defect in ["early", "", "forge", "drop", "reorder", "duplicate", ""] { try media(host, defect: defect) }
        try media(host, purpose: "companion")
        try media(host, purpose: "watch-pcm")
        try media(host, defect: "revoke")
        try reject { _ = try host.exchange(request) }
        try reject { _ = try host.exchange(hello.hello) }
        print("Passed: old ports, Watch scope, forgery, missing/reordered/replayed records, early RX-only, reconnect, revocation")
    }
}
