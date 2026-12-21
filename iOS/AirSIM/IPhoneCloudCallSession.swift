import AVFoundation
import CallKit
import Foundation
import UIKit
import UserNotifications

enum IPhoneCloudCallError: LocalizedError {
    case mediaUnavailable
    case microphonePermissionDenied
    case microphoneUnavailable
    case invalidAudioFormat
    case connectionClosed

    var errorDescription: String? {
        switch self {
        case .mediaUnavailable: return "来电没有可用的云端媒体凭证"
        case .microphonePermissionDenied: return "需要麦克风权限才能进行云端通话"
        case .microphoneUnavailable: return "当前没有可用的麦克风输入"
        case .invalidAudioFormat: return "无法建立云端通话音频格式"
        case .connectionClosed: return "模块云端语音连接已经断开"
        }
    }
}

enum CloudCallAudioState: Equatable, Sendable {
    case idle
    case connecting(attempt: Int, maximumAttempts: Int)
    case connected
    case failed(String)

    var isConnected: Bool { self == .connected }
}

enum CloudCallAudioStartupPolicy {
    static func shouldMonitorMedia(answered: Bool, lifecycleState: CallLifecycleState,
                                   isOutgoing: Bool) -> Bool {
        // An accepted incoming call can lose its active ACK along with PCM.
        // Keep bounded recovery alive; outgoing early media may legitimately be absent.
        answered && (lifecycleState == .active || (!isOutgoing && lifecycleState == .connecting))
    }

    static func shouldStart(
        answered: Bool,
        mediaPrepared: Bool,
        lifecycleState: CallLifecycleState,
        isOutgoing: Bool,
        managedByCallKit: Bool,
        callKitAudioSessionActive: Bool
    ) -> Bool {
        guard answered, mediaPrepared else { return false }
        // Incoming answer already means the user accepted the call. Waiting for a
        // separate Agent "active" control can leave the call silent forever when
        // that frame is delayed or lost; start audio once CallKit is active.
        guard lifecycleState == .active || lifecycleState == .connecting else {
            return false
        }
        return !managedByCallKit || callKitAudioSessionActive
    }
}

enum CloudMediaHealthIssue: String, Equatable, Sendable {
    case connectionLost = "connection_lost"
    case downlinkStalled = "downlink_stalled"
    case downlinkSilent = "downlink_silent"
    case uplinkStalled = "uplink_stalled"
}

enum CloudMediaHealthDecision: Equatable, Sendable {
    case none
    case rebuild(CloudMediaHealthIssue)
    case failed(CloudMediaHealthIssue)
}

struct CloudMediaHealthSnapshot: Equatable, Sendable {
    var firstDownlinkAt: Date?
    var lastDownlinkAt: Date?
    var lastUplinkAt: Date?
    var downlinkBytes: UInt64 = 0
    var downlinkFrames: UInt64 = 0
    var downlinkPeak: Int = 0
    var uplinkBytes: UInt64 = 0
    var uplinkFrames: UInt64 = 0
    var uplinkPeak: Int = 0
    var droppedFrames: UInt64 = 0
    var jitterBufferHighWatermark: Int = 0
    var rebuildCount: Int = 0
    var audioRoute = "unknown"
    var lastIssue: CloudMediaHealthIssue?
}

struct CloudMediaHealthTracker: Sendable {
    private static let stallInterval: TimeInterval = 2
    private static let silentFrameThreshold = 50
    private static let audiblePeakThreshold = 32

    private var windowStartedAt: Date
    private var consecutiveSilentFrames = 0
    private let maximumRebuilds: Int
    private(set) var snapshot = CloudMediaHealthSnapshot()

    init(startedAt: Date, maximumRebuilds: Int = 3) {
        windowStartedAt = startedAt
        self.maximumRebuilds = max(0, maximumRebuilds)
    }

    mutating func recordDownlink(
        bytes: Int,
        peak: Int,
        at timestamp: Date,
        jitterBufferFrames: Int,
        droppedFrames: Int = 0
    ) {
        guard bytes > 0 else { return }
        snapshot.firstDownlinkAt = snapshot.firstDownlinkAt ?? timestamp
        snapshot.lastDownlinkAt = timestamp
        snapshot.downlinkBytes &+= UInt64(bytes)
        snapshot.downlinkFrames &+= UInt64(max(1, bytes / 320))
        snapshot.downlinkPeak = max(snapshot.downlinkPeak, peak)
        snapshot.droppedFrames &+= UInt64(max(0, droppedFrames))
        snapshot.jitterBufferHighWatermark = max(
            snapshot.jitterBufferHighWatermark,
            max(0, jitterBufferFrames)
        )
        consecutiveSilentFrames = peak < Self.audiblePeakThreshold
            ? consecutiveSilentFrames + max(1, bytes / 320)
            : 0
    }

    mutating func recordUplink(bytes: Int, peak: Int, at timestamp: Date) {
        guard bytes > 0 else { return }
        snapshot.lastUplinkAt = timestamp
        snapshot.uplinkBytes &+= UInt64(bytes)
        snapshot.uplinkFrames &+= UInt64(max(1, bytes / 320))
        snapshot.uplinkPeak = max(snapshot.uplinkPeak, peak)
    }

    mutating func recordRoute(_ route: String) {
        let normalized = route.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.audioRoute = normalized.isEmpty ? "unknown" : normalized
    }

    func evaluate(at timestamp: Date) -> CloudMediaHealthDecision {
        let issue: CloudMediaHealthIssue?
        let lastDownlink = snapshot.lastDownlinkAt ?? windowStartedAt
        if timestamp.timeIntervalSince(lastDownlink) >= Self.stallInterval {
            issue = .downlinkStalled
        } else {
            let lastUplink = snapshot.lastUplinkAt ?? windowStartedAt
            issue = snapshot.downlinkFrames > 0 &&
                timestamp.timeIntervalSince(lastUplink) >= Self.stallInterval
                ? .uplinkStalled
                : nil
        }
        guard let issue else { return .none }
        return snapshot.rebuildCount < maximumRebuilds ? .rebuild(issue) : .failed(issue)
    }

    @discardableResult
    mutating func beginRebuild(for issue: CloudMediaHealthIssue, at timestamp: Date) -> Bool {
        guard snapshot.rebuildCount < maximumRebuilds else { return false }
        snapshot.rebuildCount += 1
        snapshot.lastIssue = issue
        windowStartedAt = timestamp
        consecutiveSilentFrames = 0
        snapshot.lastDownlinkAt = nil
        snapshot.lastUplinkAt = nil
        return true
    }
}

enum CloudMediaTransport: String, Codable, CaseIterable, Sendable {
    case legacyPCM = "legacy_pcm"
    case webRTC = "webrtc"
}

enum CloudMediaTransportNegotiator {
    static func resolve(
        requested: CloudMediaTransport,
        appSupported: Set<CloudMediaTransport>,
        agentSupported: Set<CloudMediaTransport>,
        forceLegacy: Bool
    ) -> CloudMediaTransport {
        if forceLegacy { return .legacyPCM }
        if appSupported.contains(requested), agentSupported.contains(requested) {
            return requested
        }
        return .legacyPCM
    }
}

enum CloudMediaTransportPreference {
    static let requestedKey = "airsim.cloud-media-requested-transport"
    static let forceLegacyKey = "airsim.cloud-media-force-legacy-pcm"

    static func requested(defaults: UserDefaults = .standard) -> CloudMediaTransport {
        guard let rawValue = defaults.string(forKey: requestedKey) else { return .legacyPCM }
        return CloudMediaTransport(rawValue: rawValue) ?? .legacyPCM
    }

    static func forceLegacy(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: forceLegacyKey)
    }
}

struct CloudPCMPlaybackWindow {
    static let completionType: AVAudioPlayerNodeCompletionCallbackType = .dataRendered
    private(set) var scheduledPackets = 0
    var availablePackets: Int { max(0, 2 - scheduledPackets) }
    mutating func schedulePacket() { scheduledPackets += 1 }
    mutating func didRenderPacket() { scheduledPackets = max(0, scheduledPackets - 1) }
}

/// Bounds network backlog and sends one 20 ms PCM packet at a time.
struct CloudPCMUplinkSendQueue {
    private var pending: [(pcm: Data, capturedAt: TimeInterval)] = []
    private var lastSendAt: TimeInterval?
    private(set) var inFlightAt: TimeInterval?
    private(set) var droppedPackets: UInt64 = 0
    var pendingPackets: Int { pending.count }

    mutating func enqueue(_ pcm: Data, at now: TimeInterval) {
        guard pcm.count == 320 else { return }
        pending.append((pcm, now))
        if pending.count > 12 {
            pending.removeFirst()
            droppedPackets &+= 1
        }
    }

    mutating func next(at now: TimeInterval) -> Data? {
        guard inFlightAt == nil else { return nil }
        while let first = pending.first, now - first.capturedAt > 0.25 {
            pending.removeFirst()
            droppedPackets &+= 1
        }
        guard !pending.isEmpty, lastSendAt.map({ now - $0 >= 0.019 }) ?? true else { return nil }
        lastSendAt = now
        inFlightAt = now
        return pending.removeFirst().pcm
    }

    mutating func complete() { inFlightAt = nil }
}

struct CloudPCMBufferedFrame {
    let sequence: UInt32
    let pcm: Data
}

enum CloudAudioBufferMode: String, CaseIterable {
    case automatic, stable, manual
    var title: String {
        switch self { case .automatic: return "自动（默认）"; case .stable: return "稳定优先"; case .manual: return "手动" }
    }
}

struct CloudAudioBufferPolicy: Equatable {
    static let modeKey = "airsim.cloud-audio-buffer-mode"
    static let millisecondsKey = "airsim.cloud-audio-buffer-ms"
    static let manualChoices = [240, 480, 720, 960]
    let mode: CloudAudioBufferMode
    let milliseconds: Int
    init(mode: CloudAudioBufferMode = .automatic, milliseconds: Int = 720) {
        self.mode = mode
        self.milliseconds = Self.manualChoices.contains(milliseconds) ? milliseconds : 720
    }
    static func current(defaults: UserDefaults = .standard) -> Self {
        Self(mode: CloudAudioBufferMode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? .automatic,
             milliseconds: defaults.integer(forKey: millisecondsKey))
    }
    var minimumFrames: Int { mode == .manual ? milliseconds / 20 : mode == .stable ? 12 : 4 }
    var maximumTargetFrames: Int { mode == .manual ? minimumFrames : mode == .stable ? 36 : 12 }
    var capacity: Int { mode == .automatic ? 12 : maximumTargetFrames + 2 }
    var adaptive: Bool { mode != .manual }
}

/// Raw AirSIM PCM has no wire sequence, so callers assign monotonic arrival
/// numbers. The reserve absorbs relay bursts without ever growing unbounded.
struct CloudPCMAdaptiveJitterBuffer {
    let policy: CloudAudioBufferPolicy
    init(policy: CloudAudioBufferPolicy = .init()) {
        self.policy = policy
        targetFrameCount = policy.minimumFrames
    }
    private var frames: [UInt32: CloudPCMBufferedFrame] = [:]
    private var expectedSequence: UInt32?
    private var lastArrivalAt: Date?
    private var estimatedJitter: TimeInterval = 0
    private var stableFrames = 0
    private var missingFrames = 0
    private var lastGoodPCM: Data?
    private(set) var targetFrameCount = 4
    private(set) var isPrimed = false
    private(set) var droppedFrameCount: UInt64 = 0
    private(set) var underrunCount: UInt64 = 0
    private(set) var concealedFrameCount: UInt64 = 0
    var bufferedFrameCount: Int { frames.count }

    mutating func enqueue(sequence: UInt32, pcm: Data, arrivedAt: Date) {
        guard pcm.count == 320 else { return }
        if let expectedSequence, Int32(bitPattern: sequence &- expectedSequence) < 0 {
            droppedFrameCount &+= 1
            return
        }
        guard frames[sequence] == nil else { droppedFrameCount &+= 1; return }
        if let previous = lastArrivalAt {
            let delta = arrivedAt.timeIntervalSince(previous)
            if delta >= 0 {
                estimatedJitter += (abs(delta - 0.02) - estimatedJitter) / 16
                if policy.adaptive {
                    targetFrameCount = max(targetFrameCount, min(policy.maximumTargetFrames, policy.minimumFrames + Int(estimatedJitter / 0.02)))
                }
                stableFrames = (0.015...0.025).contains(delta) ? stableFrames + 1 : 0
                if policy.adaptive, stableFrames >= 100 {
                    targetFrameCount = max(policy.minimumFrames, targetFrameCount - 1)
                    stableFrames = 0
                    trim(to: targetFrameCount + 2)
                }
            }
        }
        lastArrivalAt = arrivedAt
        frames[sequence] = CloudPCMBufferedFrame(sequence: sequence, pcm: pcm)
        trim(to: policy.capacity)
        if !isPrimed, frames.count >= targetFrameCount { isPrimed = true }
    }

    private mutating func trim(to maximum: Int) {
        while frames.count > maximum, let oldest = frames.keys.min() {
            frames.removeValue(forKey: oldest)
            droppedFrameCount &+= 1
            if let expectedSequence, Int32(bitPattern: oldest &- expectedSequence) >= 0 {
                self.expectedSequence = oldest &+ 1
            }
        }
    }

    mutating func dequeue(maxFrames: Int) -> [CloudPCMBufferedFrame] {
        guard isPrimed, maxFrames > 0 else { return [] }
        if expectedSequence == nil { expectedSequence = frames.keys.min() }
        var ready: [CloudPCMBufferedFrame] = []
        while ready.count < maxFrames, !frames.isEmpty {
            guard let expected = expectedSequence else { break }
            if let frame = frames.removeValue(forKey: expected) {
                var pcm = frame.pcm
                if missingFrames > 0, let lastGoodPCM {
                    // Five-millisecond crossfade avoids a hard edge after concealment.
                    let previous = Self.sample(lastGoodPCM, 159) / 4
                    for i in 0..<40 {
                        Self.put(&pcm, i, (previous * (40 - i) + Self.sample(pcm, i) * i) / 40)
                    }
                }
                missingFrames = 0
                lastGoodPCM = pcm
                ready.append(CloudPCMBufferedFrame(sequence: frame.sequence, pcm: pcm))
                expectedSequence = expected &+ 1
            } else if let next = frames.keys.min(), next > expected {
                let gap = Int(next - expected)
                guard gap <= 3, let lastGoodPCM else {
                    // A long outage must resynchronise instead of replaying stale speech.
                    droppedFrameCount &+= UInt64(gap)
                    expectedSequence = next
                    continue
                }
                // Short cellular packet loss: conceal each missing 20 ms frame
                // instead of jumping the playout clock and producing a click.
                var cursor = expected
                for _ in 0..<gap where ready.count < maxFrames {
                    missingFrames += 1
                    concealedFrameCount &+= 1
                    ready.append(CloudPCMBufferedFrame(
                        sequence: cursor,
                        pcm: Self.concealmentFrame(from: lastGoodPCM, missing: missingFrames)
                    ))
                    cursor &+= 1
                }
                expectedSequence = cursor > expected ? cursor : next
            } else { break }
        }
        if ready.isEmpty, frames.isEmpty {
            underrunCount &+= 1
            missingFrames += 1
            stableFrames = 0
            if missingFrames <= 2, let lastGoodPCM, let expectedSequence {
                concealedFrameCount &+= 1
                // Arrival ordinals aren't wire sequence numbers: do not advance on concealment.
                ready.append(CloudPCMBufferedFrame(
                    sequence: expectedSequence,
                    pcm: Self.concealmentFrame(from: lastGoodPCM, missing: missingFrames)
                ))
            } else {
                notePlaybackUnderrun()
            }
        }
        return ready
    }

    private static func concealmentFrame(from lastGoodPCM: Data, missing: Int) -> Data {
        var pcm = Data(repeating: 0, count: 320)
        let gain = missing <= 1 ? 0.5 : (missing == 2 ? 0.2 : 0.1)
        for i in 0..<160 {
            Self.put(&pcm, i, Int(Double(Self.sample(lastGoodPCM, i)) * gain * (1 - Double(i) / 320)))
        }
        return pcm
    }

    mutating func notePlaybackUnderrun() {
        if policy.adaptive { targetFrameCount = min(policy.maximumTargetFrames, targetFrameCount + 1) }
        stableFrames = 0
        isPrimed = false
    }

    private static func sample(_ pcm: Data, _ index: Int) -> Int {
        Int(Int16(bitPattern: UInt16(pcm[index * 2]) | UInt16(pcm[index * 2 + 1]) << 8))
    }
    private static func put(_ pcm: inout Data, _ index: Int, _ value: Int) {
        let bits = UInt16(bitPattern: Int16(clamping: value))
        pcm[index * 2] = UInt8(truncatingIfNeeded: bits)
        pcm[index * 2 + 1] = UInt8(truncatingIfNeeded: bits >> 8)
    }

    mutating func reset() { self = CloudPCMAdaptiveJitterBuffer(policy: policy) }
}

enum CloudCallRetryPolicy {
    /// CallKit 激活音频会话与 AVAudioEngine 可用之间会有短暂竞争；覆盖约 12 秒，
    /// 同时限制重试次数，避免真实权限错误形成后台空转。
    static let audioDelays: [TimeInterval] = [0, 0.35, 0.8, 1.5, 3, 6]
    static let reconnectDelays: [TimeInterval] = [0.4, 1, 2, 4]

    static func shouldRetryAudio(after error: Error) -> Bool {
        if case IPhoneCloudCallError.microphonePermissionDenied = error { return false }
        return true
    }
}

@MainActor
enum CloudCallRecoveryCoordinator {
    static func run(delays: [TimeInterval], isCurrent: () -> Bool,
                    connect: (Int) async throws -> Void,
                    connected: () -> Void, failed: (Error) -> Void) async {
        var lastError: Error = IPhoneCloudCallError.connectionClosed
        for (index, delay) in delays.enumerated() {
            guard !Task.isCancelled, isCurrent() else { return }
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, isCurrent() else { return }
            do {
                try await connect(index)
                guard !Task.isCancelled, isCurrent() else { return }
                connected()
                return
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                lastError = error
            }
        }
        guard !Task.isCancelled, isCurrent() else { return }
        failed(lastError)
    }
}

enum CloudCallAnswerPolicy {
    // Agent 的 ATA 最长会等待约 5 秒；重发间隔不能形成高频控制帧风暴。
    static let confirmationDelays: [TimeInterval] = [0, 3, 3, 4, 5]

    static func isAcknowledged(status: String) -> Bool {
        status == "answer_ok" || status == "active"
    }

    static func shouldReplayImmediately(status: String) -> Bool {
        status == "agent_ready"
    }
}

enum CloudCallTerminationCoordinator {
    static func finish(
        closeMedia: () async -> Void,
        enqueuePersistentControl: () async -> Void
    ) async {
        await closeMedia()
        await enqueuePersistentControl()
    }
}

struct CloudPCMControlMessage: Equatable, Sendable {
    // Released U30Air R21 uses early_media; v1-capable agents use the new name.
    // Both must prove the same complete call identity and neither means ACTIVE.
    func authorizesEarlyMedia(callID: String, uuid: UUID, generation: UInt64,
                              outgoing: Bool, state: CallLifecycleState) -> Bool {
        ["early_media", "early_media_ready_v1"].contains(status)
            && outgoing && state == .connecting
            && exactlyMatches(callID: callID, uuid: uuid, generation: generation)
    }

    func exactlyMatches(callID: String, uuid: UUID, generation: UInt64) -> Bool {
        self.callID == callID && self.callUUID?.lowercased() == uuid.uuidString.lowercased()
            && self.generation == generation
    }
    /// Whether a failure status is about this call's answer: full identity, and no other
    /// action. The AVF agent answers Relay events it cannot attribute with an
    /// identity-less `action_error`, which must not fail the answer.
    func identifiesAnswer(callID: String, uuid: UUID, generation: UInt64) -> Bool {
        exactlyMatches(callID: callID, uuid: uuid, generation: generation) && (action == nil || action == "answer")
    }
    func matches(callID: String, uuid: UUID, generation: UInt64) -> Bool {
        (self.callID == nil || self.callID == callID)
            && (callUUID == nil || callUUID?.lowercased() == uuid.uuidString.lowercased())
            && (self.generation == nil || self.generation == generation)
    }
    let status: String
    let message: String?
    let action: String?
    let callID: String?
    let callUUID: String?
    let generation: UInt64?
    let commandID: String?
    let traceID: String?
    let downlinkBytes: UInt64?
    let downlinkFrames: UInt64?
    let downlinkPeak: UInt64?
    /// Which side a Relay `peer_connected` event is about ("agent" is Android).
    var role: String? = nil

    private struct Payload: Decodable {
        let status: String?
        let event: String?
        let role: String?
        let message: String?
        let action: String?
        let callID: String?
        let callUUID: String?
        let generation: UInt64?
        let commandID: String?
        let traceID: String?
        let downlinkBytes: UInt64?
        let downlinkFrames: UInt64?
        let downlinkPeak: UInt64?

        enum CodingKeys: String, CodingKey {
            case status, event, message, role
            case action, generation
            case callID = "call_id"
            case callUUID = "call_uuid"
            case commandID = "command_id"
            case traceID = "trace_id"
            case downlinkBytes = "downlink_bytes"
            case downlinkFrames = "downlink_frames"
            case downlinkPeak = "downlink_peak"
        }
    }

    static func decode(_ text: String) throws -> CloudPCMControlMessage? {
        guard let data = text.data(using: .utf8) else { return nil }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard let status = payload.status ?? payload.event else { return nil }
        return CloudPCMControlMessage(
            status: status,
            message: payload.message,
            action: payload.action,
            callID: payload.callID,
            callUUID: payload.callUUID,
            generation: payload.generation,
            commandID: payload.commandID,
            traceID: payload.traceID,
            downlinkBytes: payload.downlinkBytes,
            downlinkFrames: payload.downlinkFrames,
            downlinkPeak: payload.downlinkPeak,
            role: payload.role
        )
    }

    var traceFields: [String: String] {
        var fields: [String: String] = [:]
        if let action { fields["action"] = action }
        if let callID { fields["call_id"] = callID }
        if let callUUID { fields["call_uuid"] = callUUID }
        if let generation { fields["generation"] = String(generation) }
        if let commandID { fields["command_id"] = commandID }
        if let traceID { fields["trace_id"] = traceID }
        return fields
    }
}

struct CloudCallControlCredentials: Equatable, Sendable {
    let relayURL: String
    let deviceID: String
    let deviceSecret: String
}

struct CloudCallControlReceipt: Decodable, Equatable, Sendable {
    struct Result: Decodable, Equatable, Sendable {
        let ended: Bool?
        let modemConfirmed: Bool?
        let androidConfirmed: Bool?
        let clccAttempts: Int?
        let lastCLCC: String?

        enum CodingKeys: String, CodingKey {
            case ended
            case modemConfirmed = "modem_confirmed"
            case androidConfirmed = "android_confirmed"
            case clccAttempts = "clcc_attempts"
            case lastCLCC = "last_clcc"
        }
    }

    let accepted: Bool?
    let commandID: String
    let status: String
    let agentConnected: Bool?
    let rescueCommandID: String?
    let result: Result?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case accepted, status, result, error
        case commandID = "command_id"
        case agentConnected = "agent_connected"
        case rescueCommandID = "rescue_command_id"
    }

    var isFinal: Bool {
        status == "completed" || status == "failed" || status == "expired"
    }

    var terminationConfirmed: Bool {
        status == "completed" && result?.ended == true
            && (result?.modemConfirmed == true || result?.androidConfirmed == true)
    }

    var confirmationPhase: String {
        let backend = result?.modemConfirmed == true ? "modem_confirmed" : "android_confirmed"
        return rescueCommandID == nil ? backend : "rescue_\(backend)"
    }
}

enum CloudCallControlClientError: LocalizedError {
    case invalidRelayURL
    case invalidResponse
    case rejected(String)
    case timeout
    /// HTTP 429 or 5xx: the Relay itself is out of capacity or failing, not this request.
    case relayUnavailable(status: Int, detail: String?)

    static func from(statusCode: Int, detail: String?) -> CloudCallControlClientError {
        if statusCode == 429 || statusCode >= 500 { return .relayUnavailable(status: statusCode, detail: detail) }
        return .rejected(detail ?? rejectionMessage(statusCode))
    }

    private static func rejectionMessage(_ statusCode: Int) -> String {
        "Relay 拒绝了通话控制（HTTP \(statusCode)）"
    }

    var errorDescription: String? {
        switch self {
        case .invalidRelayURL: return "Relay 地址无效"
        case .invalidResponse: return "Relay 返回了无效的通话控制响应"
        case let .rejected(message): return message
        case .timeout: return "等待 Agent 确认通话控制超时"
        case let .relayUnavailable(status, detail): return detail ?? Self.rejectionMessage(status)
        }
    }
}

@MainActor
enum CloudCallControlClient {
    static func end(_ envelope: CloudCallControlEnvelope,
                    credentials: CloudCallControlCredentials) async throws -> CloudCallControlReceipt {
        guard let agent = envelope.agentID, ["end","reject"].contains(envelope.action) else { throw VoiceError.invalid }
        func current() throws -> VoiceBinding {
            let key = try VoiceKeyStore.current(agent)
            guard key.deviceID == credentials.deviceID, key.relay == credentials.relayURL else { throw VoiceError.pairing }
            return key
        }
        let endpoint = PrivateCloud(credentials)
        let command = try PrivateCloud.Command(current(), id: envelope.commandID, value: [
            "type":"call_control", "command_id":envelope.commandID, "target_agent_id":agent, "action":envelope.action,
            "call":["call_id":envelope.callID,"call_uuid":envelope.callUUID,"generation":envelope.generation] as [String:Any]
        ])
        try await endpoint.enqueue(command)
        return try await endpoint.result(command, timeout: 8, key: current, as: CloudCallControlReceipt.self)
    }
}

/// Progress belongs to an actual cloud session, not to a CallKit presentation.
/// It never rewrites caller names and fences all callbacks by the complete attempt.
@MainActor
final class CloudAnswerProgressCoordinator {
    var onProgress: ((CloudAnswerProgress?) -> Void)?
    var onFailure: ((CloudAnswerFailure, IncomingVoIPCall) -> Void)?
    var onFailureDecided: ((CloudAnswerFailure, IncomingVoIPCall) -> Void)?
    var isCurrent: (IncomingVoIPCall) -> Bool = { _ in true }
    private let history: UserDefaults
    private let failureHold: Duration
    private(set) var progress: CloudAnswerProgress?
    private var call: IncomingVoIPCall?
    private var lastAttempt: IncomingVoIPCall?
    private var ticker: Task<Void, Never>?
    private var failureTask: Task<Void, Never>?
    private var operationID = UUID()

    init(history: UserDefaults = .standard, failureHold: Duration = .seconds(2)) {
        self.history = history
        self.failureHold = failureHold
    }

    static func sameAttempt(_ left: IncomingVoIPCall, _ right: IncomingVoIPCall) -> Bool {
        left.uuid == right.uuid && left.callID == right.callID
            && left.generation == right.generation && left.agentID == right.agentID
    }

    /// Called only after IPhoneCloudCallSession owns an incoming cloud answer.
    func begin(for incoming: IncomingVoIPCall, at now: Date = Date()) {
        guard incoming.authenticatedMediaURL != nil, !incoming.isVirtual, !incoming.isOutgoing,
              isCurrent(incoming) else { return }
        if let lastAttempt, Self.sameAttempt(lastAttempt, incoming) { return }
        cancel()
        lastAttempt = incoming
        call = incoming
        var value = CloudAnswerProgress(startedAt: now)
        value.apply(.cloudAnswerStarted, at: now)
        progress = value
        onProgress?(value)
        let operation = operationID
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.operationID == operation else { return }
                self.tick(at: Date())
            }
        }
    }

    func cancel() {
        clear()
        lastAttempt = nil
    }

    func apply(_ signal: CloudAnswerSignal, for incoming: IncomingVoIPCall, at now: Date = Date()) {
        guard let call, Self.sameAttempt(call, incoming), isCurrent(call),
              var value = progress, !value.isFinished else { return }
        value.apply(signal, at: now)
        progress = value
        resolve(at: now)
    }

    func tick(at now: Date) {
        guard let call, var value = progress, !value.isFinished else { return }
        guard isCurrent(call) else { cancel(); return }
        value.tick(at: now)
        progress = value
        resolve(at: now)
    }

    private func resolve(at now: Date) {
        guard let value = progress, let call else { return }
        if let connectedAt = value.connectedAt {
            CloudAnswerDurationHistory.record(connectedAt.timeIntervalSince(value.startedAt), defaults: history)
            clear()
        } else if let failure = value.failure {
            ticker?.cancel(); ticker = nil
            if failure == .answeredElsewhere { clear(); return }
            onFailureDecided?(failure, call)
            onProgress?(value)
            let operation = operationID
            failureTask = Task { @MainActor [weak self, failureHold] in
                try? await Task.sleep(for: failureHold)
                guard !Task.isCancelled, let self, self.operationID == operation,
                      self.isCurrent(call) else { return }
                self.clear()
                self.onFailure?(failure, call)
            }
        } else {
            onProgress?(value)
        }
    }

    private func clear() {
        operationID = UUID()
        ticker?.cancel(); ticker = nil
        failureTask?.cancel(); failureTask = nil
        progress = nil
        call = nil
        onProgress?(nil)
    }
}

/// Tells the user why a cloud answer failed once the system call screen is gone.
enum CloudAnswerFailureNotifier {
    static let identifier = "airsim.cloud-answer-failure"
    static let event = "cloud_answer_failed"

    static func content(for failure: CloudAnswerFailure) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "通话未接通"
        content.body = failure.advice.map { "\(failure.title)：\($0)" } ?? failure.title
        content.sound = .default
        content.userInfo = ["event": event]
        return content
    }

    /// The app hides notifications it does not know while it is open. This one carries
    /// the reason and the advice, which the call screen no longer shows by then.
    static func presentsInForeground(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo["event"] as? String == event
    }

    static func post(_ failure: CloudAnswerFailure) {
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content(for: failure), trigger: nil))
    }
}

/// iPhone 的公网 PCM 回退会话。PushKit 媒体密钥只保存在内存中；
/// CallKit 激活 AVAudioSession 后才启动麦克风和播放，控制 WebSocket 可提前接听模块来电。
@MainActor
final class IPhoneCloudCallSession {
    static let shared = IPhoneCloudCallSession()

    private let media: IPhoneCloudCallMediaBridge
    private(set) var call: IncomingVoIPCall?
    private(set) var answered = false
    private(set) var lifecycleState: CallLifecycleState = .idle
    private(set) var audioState: CloudCallAudioState = .idle {
        didSet {
            guard audioState != oldValue else { return }
            onAudioStateChange?(audioState)
        }
    }
    private(set) var mediaHealthSnapshot = CloudMediaHealthSnapshot() {
        didSet { onMediaHealthChange?(mediaHealthSnapshot) }
    }
    var onAudioStateChange: ((CloudCallAudioState) -> Void)?
    var onMediaHealthChange: ((CloudMediaHealthSnapshot) -> Void)?
    var onLifecycleEvent: ((CallLifecycleEvent) -> Void)?
    private var audioRetryTask: Task<Void, Never>?
    private var audioRetryID = UUID()
    private var reconnectTask: Task<Void, Never>?
    private var reconnectID = UUID()
    private var mediaHealthTask: Task<Void, Never>?
    private var mediaHealthID = UUID()
    private var mediaHealthTracker: CloudMediaHealthTracker?
    private var answerRetryTask: Task<Void, Never>?
    private var answerRetryGeneration = 0
    private var answerAcknowledged = false
    /// Set once the answer's failure is decided; no retry or replay may follow.
    private var answerAbandoned = false
    private var attemptID = UUID()
    private var systemCallID: UUID?
    private var carrierEarlyMediaEnabled = true
    private var earlyMediaReady = false
    private var earlyPlaybackNotified = false
    private(set) var earlyMediaUnavailable = false
    var isReceivingEarlyMedia: Bool { call?.isOutgoing == true && lifecycleState == .connecting && earlyMediaReady }
    var earlyMediaAudible: Bool { isReceivingEarlyMedia && media.isAudioRunning && media.hasReceivedDownlink }
    var onEarlyPlayback: (() -> Void)?
    var onAudioEngineStarted: (() -> Void)?
    /// Progress after selecting the cloud route, presented inside the app.
    let answerProgress: CloudAnswerProgressCoordinator
    var onAnswerProgress: ((CloudAnswerProgress?) -> Void)? {
        get { answerProgress.onProgress }
        set { answerProgress.onProgress = newValue }
    }

    var isPrepared: Bool { call != nil && media.isConnected }
    var hasActiveCall: Bool { call != nil && answered && lifecycleState == .active }
    private var canAttemptAudio: Bool {
        call != nil && answered && isPrepared &&
            (lifecycleState == .connecting || lifecycleState == .active)
    }
    var isRecovering: Bool { reconnectTask != nil }
    var isAudioRunning: Bool { media.isAudioRunning }

    init(binding: @escaping @MainActor (String?) throws -> VoiceBinding = { try VoiceKeyStore.current($0) },
         credential: @escaping @MainActor () -> CloudCallControlCredentials? = {
             VoIPPushController.shared.cloudCallControlCredentials()
         },
         socket: @escaping @Sendable (URLRequest) -> any CloudMediaSocket = {
             URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
                 .webSocketTask(with: $0)
         }) {
        media = IPhoneCloudCallMediaBridge(binding: binding, credential: credential, socket: socket)
        answerProgress = CloudAnswerProgressCoordinator()
        answerProgress.isCurrent = { [weak self] incoming in
            guard let self, let call = self.call, self.answered else { return false }
            return CloudAnswerProgressCoordinator.sameAttempt(call, incoming)
        }
        answerProgress.onFailure = { [weak self] failure, incoming in
            self?.finishFailedAnswer(failure, for: incoming)
        }
        answerProgress.onFailureDecided = { [weak self] _, incoming in
            self?.abandonAnswer(for: incoming)
        }
        media.onVoiceFailure = { [weak self] connection in
            Task { @MainActor in
                guard let session = self, !session.answerAbandoned else { return }
                guard session.call != nil, session.media.isCurrentConnection(connection) else { return }
                let kit = CallKitController.shared
                let systemID = session.systemCallID
                session.emitLifecycle(.failed, source: .agent, failure: VoiceError.invalid.localizedDescription)
                await session.end()
                if let systemID, kit.currentSystemCallUUID == systemID { kit.reportCurrentCallEnded(reason: .failed) }
                CloudAnswerFailureNotifier.post(.voiceAuthentication)
            }
        }
        media.onConnectionLost = { [weak self] connection in
            Task { @MainActor in
                guard let session = self, !session.answerAbandoned else { return }
                guard session.call != nil, session.media.isCurrentConnection(connection) else { return }
                session.answerAcknowledged = false
                session.requestMediaRebuild(.connectionLost)
            }
        }
        media.onControl = { [weak self] control, connection in
            Task { @MainActor in
                guard let session = self, !session.answerAbandoned else { return }
                let status = control.status
                guard let call = session.call, session.media.isCurrentConnection(connection),
                      control.matches(callID: call.callID, uuid: call.uuid, generation: call.generation) else { return }
                // A refusal must revoke the attempt before an asynchronous diagnostic write.
                session.answerProgress.apply(.control(
                    status: status, role: control.role,
                    identified: control.identifiesAnswer(callID: call.callID, uuid: call.uuid, generation: call.generation)
                ), for: call)
                await AgentVerboseTraceRecorder.shared.recordEvent(
                    source: "AGENT", category: "cloud-call-control", phase: "received",
                    title: "收到已认证的云端信令", isFailure: status == "action_error"
                )
                guard !session.answerAbandoned, session.media.isCurrentConnection(connection) else { return }
                switch status {
                case "early_media", "early_media_ready_v1":
                    // New capability requires all identity fields (legacy controls
                    // without them cannot authorize pre-connect media).
                    guard CarrierRingbackPreference.allowsReceiveOnly(enabled: session.carrierEarlyMediaEnabled,
                        outgoing: call.isOutgoing, state: session.lifecycleState), control.authorizesEarlyMedia(callID: call.callID, uuid: call.uuid,
                        generation: call.generation, outgoing: call.isOutgoing, state: session.lifecycleState) else { return }
                    session.earlyMediaReady = true
                    session.earlyMediaUnavailable = false
                    if CallKitController.shared.audioSessionIsActive { session.startAudioWithRetry() }
                case "early_media_unavailable":
                    guard session.lifecycleState == .connecting,
                          control.exactlyMatches(callID: call.callID, uuid: call.uuid, generation: call.generation) else { return }
                    session.earlyMediaReady = false
                    session.earlyMediaUnavailable = true
                    session.media.stopAudio()
                case _ where CloudCallAnswerPolicy.isAcknowledged(status: status):
                    guard session.media.isAuthenticated else { return }
                    session.confirmAnswer()
                    if status == "answer_ok", CallKitController.shared.audioSessionIsActive {
                        session.startAudioWithRetry()
                    }
                    if status == "active" {
                        session.earlyMediaReady = false
                        if session.lifecycleState != .active { session.media.stopAudio() } // fence receive-only generation
                        session.emitLifecycle(.active, source: .agent, traceID: control.traceID)
                        if CallKitController.shared.audioSessionIsActive { session.startAudioWithRetry() }
                    }
                case _ where CloudCallAnswerPolicy.shouldReplayImmediately(status: status):
                    session.replayAnswerIfNeeded()
                case "ownership_lost":
                    session.emitLifecycle(.ended, source: .relay, traceID: control.traceID)
                    CallKitController.shared.reportCurrentCallEnded(reason: .answeredElsewhere)
                    session.stop()
                case "rejected", "ended", "remote_ended":
                    session.emitLifecycle(
                        .ended,
                        source: status == "remote_ended" ? .relay : .agent,
                        traceID: control.traceID
                    )
                    CallKitController.shared.reportCurrentCallEnded(reason: .remoteEnded)
                    session.stop()
                case "pcm_recovering":
                    session.audioState = .connecting(
                        attempt: 1,
                        maximumAttempts: CloudCallRetryPolicy.reconnectDelays.count
                    )
                default:
                    break
                }
            }
        }
        media.onDownlinkPlayback = { [weak self] connection in
            Task { @MainActor in
                guard let session = self, !session.answerAbandoned else { return }
                if session.media.isCurrentConnection(connection), session.earlyMediaAudible, !session.earlyPlaybackNotified {
                    session.earlyPlaybackNotified = true
                    session.onEarlyPlayback?()
                }
                if session.media.isCurrentConnection(connection), session.hasActiveCall, session.media.isAudioRunning {
                    session.audioState = .connected
                }
                // Voice arriving is proof of connection even if ACTIVE was lost in a reconnect.
                if session.media.isCurrentConnection(connection), let call = session.call {
                    session.answerProgress.apply(.downlinkAudio, for: call)
                }
            }
        }
        media.onDownlinkFrame = { [weak self] bytes, peak, jitterBufferFrames, droppedFrames, connection in
            Task { @MainActor in
                guard let session = self, !session.answerAbandoned else { return }
                guard session.call != nil, session.media.isCurrentConnection(connection) else { return }
                session.mediaHealthTracker?.recordDownlink(
                    bytes: bytes,
                    peak: peak,
                    at: Date(),
                    jitterBufferFrames: jitterBufferFrames,
                    droppedFrames: droppedFrames
                )
                session.publishMediaHealth()
            }
        }
        media.onUplinkFrame = { [weak self] bytes, peak, connection in
            Task { @MainActor in
                guard let session = self, !session.answerAbandoned else { return }
                guard session.call != nil, session.media.isCurrentConnection(connection) else { return }
                session.mediaHealthTracker?.recordUplink(bytes: bytes, peak: peak, at: Date())
                session.publishMediaHealth()
            }
        }
    }

    func answer(_ incoming: IncomingVoIPCall) async throws {
        let callChanged = call.map { !CloudAnswerProgressCoordinator.sameAttempt($0, incoming) } ?? true
        if !callChanged, answerAbandoned { return }
        guard incoming.authenticatedMediaURL != nil else {
            throw IPhoneCloudCallError.mediaUnavailable
        }
        do {
            let binding = try media.binding(incoming.agentID)
            guard binding.verified else { throw VoiceError.pairing }
        } catch {
            CloudAnswerFailureNotifier.post(.voiceAuthentication)
            throw error
        }
        // CallKit owns the shared AVAudioSession after didActivate. Re-setting its
        // category from the cloud answer backend makes iOS deactivate the system
        // call audio a moment after answer. Configure only before CallKit activates.
        if !CallKitController.shared.audioSessionIsActive {
            try media.prepareForCallKit()
        }
        if callChanged {
            if call != nil { stop() }
            media.configureAudioBuffer(CloudAudioBufferPolicy.current())
        }
        let attempt = attemptID
        systemCallID = CallKitController.shared.currentSystemCallUUID
        call = incoming
        answered = true
        emitLifecycle(.connecting, source: .callKit)
        audioState = .connecting(attempt: 1, maximumAttempts: CloudCallRetryPolicy.audioDelays.count)
        answerAcknowledged = false
        if callChanged { carrierEarlyMediaEnabled = CarrierRingbackPreference.isEnabled(); earlyMediaReady = false; earlyPlaybackNotified = false; earlyMediaUnavailable = false }
        if callChanged || mediaHealthTracker == nil {
            mediaHealthTracker = CloudMediaHealthTracker(startedAt: Date(), maximumRebuilds: 3)
            mediaHealthTracker?.recordRoute(media.audioRouteDescription)
            publishMediaHealth()
        }
        // The cloud's time limit starts here, not while a local route was tried first.
        answerProgress.begin(for: incoming)
        // HTTP answer has no authenticated peer challenge. Only the WSS proof can answer.
        guard attemptID == attempt, !answerAbandoned else { return }
        if callChanged || !media.isConnected {
            media.stop()
            do {
                try await media.connect(call: incoming)
            } catch {
                // 系统接听动作不能因为第一次 WebSocket 建连抖动而直接失败。
                // 保留同一通话并在后台有界重连，成功后再补发 answer 控制帧。
                guard attemptID == attempt, answered, !answerAbandoned else { return }
                requestMediaRebuild(.connectionLost)
                scheduleAnswerConfirmation(for: incoming)
                return
            }
        }
        guard attemptID == attempt, answered, !answerAbandoned else { return }
        scheduleAnswerConfirmation(for: incoming)
    }

    /// Ends a failed cloud answer. Android ends the carrier call only when the failure
    /// says so (a refused call keeps ringing; another device's answer is never ended).
    private func finishFailedAnswer(_ failure: CloudAnswerFailure, for incoming: IncomingVoIPCall) {
        let uuid = incoming.uuid
        guard let call, answered, CloudAnswerProgressCoordinator.sameAttempt(call, incoming) else { return }
        let callKit = CallKitController.shared
        guard CloudAnswerProgressPolicy.mayEnd(failed: uuid, systemCall: callKit.currentSystemCallUUID,
                                               sessionCall: call.uuid) else { return }
        let envelope = failure.endsAndroidCall ? media.controlEnvelope(action: "end", call: call) : nil
        let credentials = envelope == nil ? nil : VoIPPushController.shared.cloudCallControlCredentials()
        emitLifecycle(.failed, source: .agent, failure: failure.title)
        if callKit.currentSystemCallUUID == uuid { callKit.reportCurrentCallEnded(reason: .failed) }
        stop()
        if let envelope, let credentials { submitPersistentControl(envelope, credentials: credentials) }
        if failure.notifies { CloudAnswerFailureNotifier.post(failure) }
    }

    func reject(_ incoming: IncomingVoIPCall) async throws {
        call = incoming
        answered = false
        guard let envelope = media.controlEnvelope(action: "reject", call: incoming),
              let credentials = VoIPPushController.shared.cloudCallControlCredentials() else {
            stop()
            throw IPhoneCloudCallError.mediaUnavailable
        }
        stop()
        submitPersistentControl(envelope, credentials: credentials)
    }

    func end() async {
        guard let call else {
            stop()
            return
        }
        let action = answered ? "end" : "reject"
        let envelope = media.controlEnvelope(action: action, call: call)
        let credentials = VoIPPushController.shared.cloudCallControlCredentials()
        await CloudCallTerminationCoordinator.finish(
            closeMedia: { [weak self] in self?.stop() },
            enqueuePersistentControl: { [weak self] in
                guard let self else { return }
                guard let envelope, let credentials else {
                    await self.tracePersistentControlUnavailable(action: action, call: call)
                    return
                }
                self.submitPersistentControl(envelope, credentials: credentials)
            }
        )
    }

    /// A cancelled dial can return a cloud identity after its UI is gone. End
    /// exactly that remote call without replacing/stopping a newer media session.
    func endUnadoptedOutgoing(_ outgoing: IncomingVoIPCall) {
        guard let envelope = media.controlEnvelope(action: "end", call: outgoing),
              let credentials = VoIPPushController.shared.cloudCallControlCredentials() else {
            Task { await tracePersistentControlUnavailable(action: "end", call: outgoing) }
            return
        }
        submitPersistentControl(envelope, credentials: credentials)
    }

    private func submitPersistentControl(
        _ envelope: CloudCallControlEnvelope,
        credentials: CloudCallControlCredentials
    ) {
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AirSIMCallControl")
        Task { @MainActor in
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
            do {
                await tracePersistentControl(envelope, phase: "submitting")
                let final = try await CloudCallControlClient.end(envelope, credentials: credentials)
                guard final.terminationConfirmed else {
                    throw CloudCallControlClientError.rejected(
                        final.error ?? "Agent 未确认蜂窝通话已经结束"
                    )
                }
                await tracePersistentControl(
                    envelope,
                    phase: final.confirmationPhase,
                    detail: [
                        final.result?.modemConfirmed == true
                            ? "CLCC 检查 \(final.result?.clccAttempts ?? 0) 次"
                            : "Android Telecom 已确认通话结束",
                        final.rescueCommandID.map { "救援命令 \($0)" },
                    ].compactMap { $0 }.joined(separator: " · ")
                )
                emitLifecycle(from: envelope, state: .ended, source: .relay)
            } catch {
                await tracePersistentControl(
                    envelope,
                    phase: "failed",
                    detail: error.localizedDescription,
                    isFailure: true
                )
                // Hanging up is local-first. If the Android/Relay receipt is late
                // or lost, do not surface a false "call failed" alert; the user
                // already ended the call on iPhone.
                if envelope.action == "end" || envelope.action == "reject" {
                    emitLifecycle(from: envelope, state: .ended, source: .relay)
                } else {
                    emitLifecycle(
                        from: envelope,
                        state: .failed,
                        source: .relay,
                        failure: error.localizedDescription
                    )
                }
            }
        }
    }

    private func emitLifecycle(
        _ state: CallLifecycleState,
        source: CallLifecycleSource,
        traceID: String? = nil,
        failure: String? = nil
    ) {
        guard let call else { return }
        lifecycleState = state
        CallKitController.shared.observeCloudHistory(call, state: state, at: Date())
        onLifecycleEvent?(CallLifecycleEvent(
            callID: call.callID,
            callUUID: call.uuid,
            generation: call.generation,
            state: state,
            source: source,
            timestamp: Date(),
            traceID: traceID,
            failure: failure
        ))
    }

    private func emitLifecycle(
        from envelope: CloudCallControlEnvelope,
        state: CallLifecycleState,
        source: CallLifecycleSource,
        failure: String? = nil
    ) {
        guard let uuid = UUID(uuidString: envelope.callUUID) else { return }
        // A delayed receipt still goes to the lifecycle merger, but must never
        // overwrite the media state of a subsequent call.
        if call?.uuid == uuid { lifecycleState = state }
        onLifecycleEvent?(CallLifecycleEvent(
            callID: envelope.callID,
            callUUID: uuid,
            generation: envelope.generation,
            state: state,
            source: source,
            timestamp: Date(),
            traceID: envelope.traceID,
            failure: failure
        ))
    }

    private func tracePersistentControlUnavailable(action: String, call: IncomingVoIPCall) async {
        await AgentVerboseTraceRecorder.shared.recordEvent(
            source: "APP",
            category: "cloud-call-control",
            phase: "credentials_unavailable",
            title: "云端信令不可用",
            detail: "缺少 Relay 设备凭证",
            isFailure: true
        )
    }

    private func tracePersistentControl(
        _ envelope: CloudCallControlEnvelope,
        phase: String,
        detail: String = "",
        isFailure: Bool = false
    ) async {
        await AgentVerboseTraceRecorder.shared.recordEvent(
            source: "APP",
            category: "cloud-call-control",
            phase: phase,
            title: "云端信令",
            isFailure: isFailure
        )
    }

    func prepareAudioForCallKit() throws {
        try media.prepareForCallKit()
    }

    func startAudio() throws {
        guard isPrepared else { throw IPhoneCloudCallError.connectionClosed }
        Task { await AgentVerboseTraceRecorder.shared.recordAudioStartup(phase: "phone_start") }
        let receiveOnly = call?.isOutgoing == true && lifecycleState == .connecting
        guard !receiveOnly || (carrierEarlyMediaEnabled && earlyMediaReady) else { return }
        try media.startAudio(receiveOnly: receiveOnly)
        onAudioEngineStarted?()
        Task { await AgentVerboseTraceRecorder.shared.recordAudioStartup(phase: "engine_ready") }
        mediaHealthTracker?.recordRoute(media.audioRouteDescription)
        publishMediaHealth()
        if !receiveOnly { startMediaHealthMonitoring() }
    }

    func startAudioWithRetry() {
        guard canAttemptAudio, media.isAuthenticated else { return }
        if call?.isOutgoing == true && lifecycleState == .connecting && (!carrierEarlyMediaEnabled || !earlyMediaReady) { return }
        if media.isAudioRunning {
            // An engine can run with zero received PCM. Do not erase a pending
            // answer failure or claim connected merely because the graph exists.
            if media.hasReceivedDownlink { audioState = .connected }
            startMediaHealthMonitoring()
            traceAudio(phase: "already_running", title: "iPhone 云端音频已在运行")
            return
        }
        guard audioRetryTask == nil else { return }
        let id = UUID()
        audioRetryID = id
        audioRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if audioRetryID == id { audioRetryTask = nil } }
            let delays = CloudCallRetryPolicy.audioDelays
            for (index, delay) in delays.enumerated() {
                guard !Task.isCancelled, canAttemptAudio else { return }
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled, canAttemptAudio else { return }
                audioState = .connecting(attempt: index + 1, maximumAttempts: delays.count)
                guard isPrepared else { continue }
                traceAudio(
                    phase: "start_attempt",
                    title: "启动 iPhone 云端音频",
                    attempt: index + 1
                )
                do {
                    try startAudio()
                    audioState = media.hasReceivedDownlink
                        ? .connected
                        : .connecting(attempt: index + 1, maximumAttempts: delays.count)
                    traceAudio(
                        phase: "started",
                        title: "iPhone 云端音频已启动",
                        attempt: index + 1
                    )
                    return
                } catch {
                    let nsError = error as NSError
                    traceAudio(
                        phase: "start_failed",
                        title: "iPhone 云端音频启动失败",
                        detail: "\(nsError.domain) \(nsError.code) · \(error.localizedDescription)",
                        attempt: index + 1,
                        isFailure: true
                    )
                    guard CloudCallRetryPolicy.shouldRetryAudio(after: error),
                          index + 1 < delays.count else {
                        audioState = .failed(error.localizedDescription)
                        return
                    }
                }
            }
            audioState = .failed("云端 PCM 多次启动失败，请检查麦克风与网络")
        }
    }

    private func traceAudio(
        phase: String,
        title: String,
        detail: String = "",
        attempt: Int? = nil,
        isFailure: Bool = false
    ) {
        guard let call else { return }
        var fields = [
            "call_id": call.callID,
            "call_uuid": call.uuid.uuidString.lowercased(),
            "generation": String(call.generation),
            "audio_route": media.audioRouteDescription,
            "downlink_received": String(media.hasReceivedDownlink),
        ]
        if let attempt { fields["attempt"] = String(attempt) }
        Task {
            await AgentVerboseTraceRecorder.shared.recordEvent(
                source: "APP",
                category: "cloud-call-audio",
                phase: phase,
                title: title,
                detail: detail,
                fields: fields,
                isFailure: isFailure
            )
        }
    }

    func stopAudio() {
        audioRetryTask?.cancel()
        audioRetryTask = nil
        mediaHealthTask?.cancel()
        mediaHealthTask = nil
        media.stopAudio()
        audioState = hasActiveCall
            ? .connecting(attempt: 1, maximumAttempts: CloudCallRetryPolicy.audioDelays.count)
            : .idle
    }
    func setMuted(_ muted: Bool) { media.setMuted(muted) }

    func recordAudioRoute(_ route: String) {
        guard call != nil else { return }
        mediaHealthTracker?.recordRoute(route)
        publishMediaHealth()
    }

    // The presentation may remain for two seconds. The right to answer ends now.
    private func revokeMedia() {
        attemptID = UUID()
        media.stop()
        answerRetryGeneration &+= 1
        answerRetryTask?.cancel()
        answerRetryTask = nil
        audioRetryTask?.cancel()
        audioRetryTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        mediaHealthTask?.cancel()
        mediaHealthTask = nil
    }

    func stop() {
        revokeMedia()
        answerProgress.cancel()
        call = nil
        answered = false
        lifecycleState = .idle
        earlyMediaReady = false
        earlyPlaybackNotified = false; earlyMediaUnavailable = false
        answerAcknowledged = false
        answerAbandoned = false
        systemCallID = nil
        audioState = .idle
        mediaHealthTracker = nil
        mediaHealthSnapshot = CloudMediaHealthSnapshot()
    }

    private func scheduleAnswerConfirmation(for incoming: IncomingVoIPCall) {
        // A media reconnect during the failure hold must not start asking again.
        guard !answerAbandoned else { return }
        answerRetryGeneration &+= 1
        let generation = answerRetryGeneration
        answerRetryTask?.cancel()
        answerRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if answerRetryGeneration == generation { answerRetryTask = nil }
            }
            for delay in CloudCallAnswerPolicy.confirmationDelays {
                guard !Task.isCancelled,
                      answered,
                      !answerAcknowledged,
                      call?.uuid == incoming.uuid else { return }
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled,
                      answered,
                      !answerAcknowledged,
                      call?.uuid == incoming.uuid else { return }
                media.sendHello(call: incoming)
            }
            guard answered, !answerAcknowledged, call?.uuid == incoming.uuid else { return }
            audioState = .failed("模块未确认接听，正在等待 Agent 控制通道恢复")
        }
    }

    private func replayAnswerIfNeeded() {
        guard answered, !answerAcknowledged, !answerAbandoned, let call else { return }
        media.sendHello(call: call)
    }

    /// The answer failed and the failure is on screen: stop asking Android to pick up.
    /// A retry that succeeded now (for example once Shizuku is back) would connect the
    /// caller to nobody.
    private func abandonAnswer(for incoming: IncomingVoIPCall) {
        guard let call, CloudAnswerProgressCoordinator.sameAttempt(call, incoming) else { return }
        answerAbandoned = true
        revokeMedia()
    }

    private func confirmAnswer() {
        answerAcknowledged = true
        answerRetryGeneration &+= 1
        answerRetryTask?.cancel()
        answerRetryTask = nil
    }

    private func requestMediaRebuild(_ issue: CloudMediaHealthIssue) {
        guard !answerAbandoned, reconnectTask == nil, let call, answered else { return }
        if mediaHealthTracker == nil {
            mediaHealthTracker = CloudMediaHealthTracker(startedAt: Date(), maximumRebuilds: 3)
        }
        guard mediaHealthTracker?.beginRebuild(for: issue, at: Date()) == true else {
            media.stop()
            audioState = .failed("云端媒体已完成 3 次重建，停止自动重试")
            publishMediaHealth()
            traceMediaHealth(issue: issue, phase: "rebuild_exhausted", call: call, isFailure: true)
            return
        }
        publishMediaHealth()
        traceMediaHealth(issue: issue, phase: "rebuilding", call: call)
        recoverConnectionIfNeeded()
    }

    private var shouldMonitorMedia: Bool {
        CloudCallAudioStartupPolicy.shouldMonitorMedia(answered: answered,
            lifecycleState: lifecycleState, isOutgoing: call?.isOutgoing == true)
    }

    private func startMediaHealthMonitoring() {
        guard mediaHealthTask == nil else { return }
        let id = UUID()
        mediaHealthID = id
        mediaHealthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if mediaHealthID == id { mediaHealthTask = nil } }
            while !Task.isCancelled, shouldMonitorMedia, media.isAudioRunning {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, shouldMonitorMedia, media.isAudioRunning,
                      let decision = mediaHealthTracker?.evaluate(at: Date()) else { continue }
                switch decision {
                case .none:
                    continue
                case let .rebuild(issue):
                    requestMediaRebuild(issue)
                    return
                case let .failed(issue):
                    audioState = .failed("云端媒体质量异常：\(issue.rawValue)")
                    if let call {
                        traceMediaHealth(issue: issue, phase: "failed", call: call, isFailure: true)
                    }
                    return
                }
            }
        }
    }

    private func publishMediaHealth() {
        mediaHealthSnapshot = mediaHealthTracker?.snapshot ?? CloudMediaHealthSnapshot()
    }

    private func traceMediaHealth(
        issue: CloudMediaHealthIssue,
        phase: String,
        call: IncomingVoIPCall,
        isFailure: Bool = false
    ) {
        let snapshot = mediaHealthSnapshot
        Task {
            await AgentVerboseTraceRecorder.shared.recordEvent(
                source: "APP",
                category: "cloud-media-health",
                phase: phase,
                title: "云端媒体自愈",
                detail: issue.rawValue,
                fields: [
                    "call_id": call.callID,
                    "call_uuid": call.uuid.uuidString.lowercased(),
                    "generation": String(call.generation),
                    "rebuild_count": String(snapshot.rebuildCount),
                    "downlink_frames": String(snapshot.downlinkFrames),
                    "uplink_frames": String(snapshot.uplinkFrames),
                    "audio_route": snapshot.audioRoute,
                ],
                isFailure: isFailure
            )
        }
    }

    private func recoverConnectionIfNeeded() {
        guard !answerAbandoned, reconnectTask == nil, let call, answered,
              call.authenticatedMediaURL != nil else { return }
        media.stopAudio()
        audioState = .connecting(attempt: 1, maximumAttempts: CloudCallRetryPolicy.reconnectDelays.count)
        let id = UUID()
        reconnectID = id
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if reconnectID == id { reconnectTask = nil } }
            let delays = CloudCallRetryPolicy.reconnectDelays
            await CloudCallRecoveryCoordinator.run(
                delays: delays,
                isCurrent: { !self.answerAbandoned && self.answered && self.reconnectID == id &&
                    self.call.map { CloudAnswerProgressCoordinator.sameAttempt($0, call) } == true },
                connect: { index in
                    self.audioState = .connecting(attempt: index + 1, maximumAttempts: delays.count)
                    self.media.stop()
                    try await self.media.connect(call: call)
                }, connected: {
                    self.answerAcknowledged = false
                    self.replayAnswerIfNeeded()
                    self.scheduleAnswerConfirmation(for: call)
                    self.startAudioWithRetry()
                }, failed: { error in
                    self.audioState = .failed(error.localizedDescription)
                    self.emitLifecycle(.failed, source: .relay, traceID: nil, failure: error.localizedDescription)
                    CallKitController.shared.reportCurrentCallEnded(reason: .failed)
                    self.stop()
                }
            )
        }
    }
}

private struct CloudCallControlOperationIdentity {
    let commandID: String
    let traceID: String
}

/// URLSession ping cancellation can race the explicit stopped/identity check.
/// A CheckedContinuation must be resumed exactly once, otherwise Swift traps.
private final class OneShotThrowingContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let continuation: CheckedContinuation<Void, Error>

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume() { resume(with: .success(())) }

    func resume(throwing error: Error) { resume(with: .failure(error)) }

    private func resume(with result: Result<Void, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

/// Confined to the media queue. Coalesces route notifications and bounds local
/// engine recovery; it never reconnects signaling, sends answer, or dials.
final class CloudAudioRouteRecovery {
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let eligible: () -> Bool
    private let rebuild: () throws -> Void
    private let completed: (Error?) -> Void
    private var generation = UUID()
    private let delays: [TimeInterval] = [0.15, 0.35, 0.75]

    init(schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void,
         eligible: @escaping () -> Bool, rebuild: @escaping () throws -> Void,
         completed: @escaping (Error?) -> Void) {
        self.schedule = schedule; self.eligible = eligible
        self.rebuild = rebuild; self.completed = completed
    }
    func request() {
        guard eligible() else { return }
        generation = UUID()
        enqueue(generation, attempt: 0)
    }
    func invalidate() { generation = UUID() }
    private func enqueue(_ token: UUID, attempt: Int) {
        schedule(delays[attempt]) { [weak self] in
            guard let self, self.generation == token, self.eligible() else { return }
            do { try self.rebuild(); self.completed(nil) }
            catch {
                guard self.generation == token, self.eligible() else { return }
                if attempt + 1 < self.delays.count { self.enqueue(token, attempt: attempt + 1) }
                else { self.completed(error) }
            }
        }
    }
}

protocol CloudMediaSocket: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
}

extension URLSessionWebSocketTask: CloudMediaSocket {}

private final class IPhoneCloudCallMediaBridge: @unchecked Sendable {
    let binding: @MainActor (String?) throws -> VoiceBinding
    private let credential: @MainActor () -> CloudCallControlCredentials?
    private let makeSocket: @Sendable (URLRequest) -> any CloudMediaSocket
    var onConnectionLost: ((UUID) -> Void)?
    var onVoiceFailure: ((UUID) -> Void)?
    private var voice: VoiceSession?
    private var voiceAnswer: CloudCallControlEnvelope?
    var isAuthenticated: Bool { queue.sync { !stopped && voice?.authenticated == true } }
    var onControl: ((CloudPCMControlMessage, UUID) -> Void)?
    var onDownlinkPlayback: ((UUID) -> Void)?
    var onDownlinkFrame: ((_ bytes: Int, _ peak: Int, _ jitterBufferFrames: Int, _ droppedFrames: Int, _ connection: UUID) -> Void)?
    var onUplinkFrame: ((_ bytes: Int, _ peak: Int, _ connection: UUID) -> Void)?

    private let queue = DispatchQueue(label: "com.example.airsim.iphone-cloud-media", qos: .userInteractive)
    private var webSocket: (any CloudMediaSocket)?
    private var relayLease: RelayEgressGate.Lease?
    private var connectionID = UUID()
    private var pendingPing: OneShotThrowingContinuation?
    // Revocation cannot sit behind a queued challenge. Serialize it with the final
    // socket submission, leaving crypto, audio work and asynchronous completion outside.
    private let permissionLock = NSLock()
    private var permittedID: UUID?
    func isCurrentConnection(_ id: UUID) -> Bool { permissionLock.withLock { permittedID == id } }

    private func submit(_ message: URLSessionWebSocketTask.Message, to socket: any CloudMediaSocket,
                        completion: @escaping @Sendable (Error?) -> Void) {
        permissionLock.withLock {
            guard permittedID == connectionID, !stopped, webSocket === socket else { return }
            socket.send(message, completionHandler: completion)
        }
    }
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var encoder: IPhoneCloudVoicePCMEncoder?
    private var uplinkBuffer = Data()
    private var uplinkSender = CloudPCMUplinkSendQueue()
    private var uplinkTimer: DispatchSourceTimer?
    private var playbackTimer: DispatchSourceTimer?
    private var uplinkGeneration = UUID()
    private var jitterBuffer = CloudPCMAdaptiveJitterBuffer()
    // Per-call snapshot survives socket/audio-route rebuilds; never delays capture.
    func configureAudioBuffer(_ policy: CloudAudioBufferPolicy) {
        queue.sync { jitterBuffer = CloudPCMAdaptiveJitterBuffer(policy: policy) }
    }
    private var playbackWindow = CloudPCMPlaybackWindow()
    private var playbackGeneration = UUID()
    private var downlinkSequence: UInt32 = 0
    private var receivedDownlink = false
    private var muted = false
    private var stopped = true
    private var controlOperations: [String: CloudCallControlOperationIdentity] = [:]
    private var lastQualityTraceAt: TimeInterval = 0
    private var engineConfigurationObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var audioRecoveryDesired = false
    private var outputRouteSignature = ""
    private lazy var routeRecovery = CloudAudioRouteRecovery(
        schedule: { [weak self] delay, work in
            self?.queue.asyncAfter(deadline: .now() + delay, execute: DispatchWorkItem(block: work))
        }, eligible: { [weak self] in
            guard let self else { return false }
            return !self.stopped && self.webSocket != nil && self.audioRecoveryDesired
        }, rebuild: { [weak self] in
            guard let self else { return }
            // Keep receiveOnly and mute intent, but discard stale engine buffers,
            // capture callbacks and format. No shared AVAudioSession reconfiguration.
            self.stopAudioLocked(invalidateRecovery: false)
            try self.startAudioLocked()
        }, completed: { [weak self] error in
            guard let self else { return }
            let fields = ["route": self.audioRouteDescription, "receive_only": String(self.receiveOnly),
                          "engine_running": String(self.engine?.isRunning == true),
                          "error_code": error.map { String(($0 as NSError).code) } ?? "0"]
            Task { await AgentVerboseTraceRecorder.shared.recordEvent(source: "APP", category: "cloud-call-audio",
                phase: error == nil ? "route_recovered" : "route_recovery_failed",
                title: "云端音频输出恢复", fields: fields, isFailure: error != nil) }
        })

    init(binding: @escaping @MainActor (String?) throws -> VoiceBinding,
         credential: @escaping @MainActor () -> CloudCallControlCredentials?,
         socket: @escaping @Sendable (URLRequest) -> any CloudMediaSocket) {
        self.credential = credential
        self.binding = binding
        makeSocket = socket
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.audioRecoveryDesired, !self.stopped else { return }
                let signature = self.currentOutputRouteSignature()
                guard signature != self.outputRouteSignature else { return }
                self.outputRouteSignature = signature
                self.routeRecovery.request()
            }
        }
    }
    deinit {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        if let engineConfigurationObserver { NotificationCenter.default.removeObserver(engineConfigurationObserver) }
    }
    private func currentOutputRouteSignature() -> String {
        let session = AVAudioSession.sharedInstance()
        return session.currentRoute.outputs.map { $0.uid + ":" + $0.portType.rawValue }.joined(separator: ",")
            + ":" + String(session.sampleRate) + ":" + String(session.outputNumberOfChannels)
    }

    var isConnected: Bool {
        queue.sync { webSocket != nil && !stopped }
    }

    var isAudioRunning: Bool { queue.sync { engine?.isRunning == true } }
    var hasReceivedDownlink: Bool { queue.sync { receivedDownlink } }

    var audioRouteDescription: String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { $0.portType.rawValue }
        return outputs.isEmpty ? "unknown" : outputs.joined(separator: ",")
    }

    func prepareForCallKit() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.02)
        // The shared controller resets routing once per new CallKit call.
        // Reconnection/preparation must not erase a later speaker selection.
    }

    @MainActor
    func connect(call: IncomingVoIPCall) async throws {
        let binding = try self.binding(call.agentID)
        try Task.checkCancellation()
        guard binding.verified, let credentials = credential(),
              credentials.deviceID == binding.deviceID, credentials.relayURL == binding.relay,
              let request = call.mediaRequest(relay: binding.relay, credential: credentials.deviceSecret) else {
            throw IPhoneCloudCallError.mediaUnavailable
        }
        let id = UUID()
        let lease = try RelayEgressGate.shared.admitSocket { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.connectionID == id else { return }
                self.webSocket?.cancel(with: .goingAway, reason: nil)
            }
        }
        permissionLock.withLock { permittedID = id }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            let gate = OneShotThrowingContinuation(continuation)
            queue.async { [weak self] in
                guard let self, self.isCurrentConnection(id), lease.isCurrent else {
                    lease.close()
                    gate.resume(throwing: IPhoneCloudCallError.connectionClosed)
                    return
                }
                do {
                    voice = try VoiceSession(binding: binding, call: .init(id: call.callID, uuid: call.uuid,
                        generation: call.generation, outgoing: call.isOutgoing))
                } catch {
                    lease.close()
                    gate.resume(throwing: error)
                    return
                }
                lastSignal = 0
                stopped = false
                voiceAnswer = controlEnvelopeLocked(action: "answer", call: call)
                relayLease = lease
                connectionID = id
                pendingPing = gate
                // Bound each attempt: the default 60 s handshake timeout kept a dead
                // Relay looking like "connecting" for minutes.
                let socket = makeSocket(request)
                webSocket = socket
                queue.asyncAfter(deadline: .now() + 9) { [weak self, weak socket] in
                    guard let self, let socket, self.webSocket === socket, !self.stopped,
                          self.voice?.authenticated != true else { return }
                    self.failVoice()
                }
                let admitted = permissionLock.withLock {
                    guard self.permittedID == id else { return false }
                    socket.resume()
                    return true
                }
                guard admitted else { closeMedia(.normalClosure); return }
                receiveNext(socket)
                socket.sendPing { [weak self, weak socket] error in
                    guard let self, let socket else {
                        gate.resume(throwing: IPhoneCloudCallError.connectionClosed)
                        return
                    }
                    self.queue.async {
                        if self.pendingPing === gate { self.pendingPing = nil }
                        if !self.isCurrentConnection(id) || self.stopped || self.webSocket !== socket {
                            gate.resume(throwing: IPhoneCloudCallError.connectionClosed)
                        } else if let error {
                            gate.resume(throwing: error)
                        } else {
                            gate.resume()
                        }
                    }
                }
            }
        }
    }

    func sendHello(call: IncomingVoIPCall) {
        queue.async { [weak self] in
            guard let self, !stopped, let voice, !voice.authenticated,
                  voice.call.uuid == call.uuid, voice.call.generation == call.generation,
                  let hello = controlEnvelopeLocked(action: "voice_hello", call: call) else { return }
            sendProof(voice.hello(hello))
        }
    }

    private func sendProof(_ envelope: CloudCallControlEnvelope) {
        guard !stopped, let socket = webSocket, let voice,
              let data = try? JSONEncoder().encode(envelope),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              let sealed = try? voice.binding.cloud().seal("control",envelope.callUUID,fields),
              let message = try? JSONSerialization.data(withJSONObject: ["box":sealed]),
              let text = String(data: message, encoding: .utf8) else { return }
        submit(.string(text), to: socket) { error in
            if error != nil { socket.cancel(with: .goingAway, reason: nil) }
        }
    }

    func controlEnvelope(action: String, call: IncomingVoIPCall) -> CloudCallControlEnvelope? {
        queue.sync { controlEnvelopeLocked(action: action, call: call) }
    }

    private func controlEnvelopeLocked(
        action: String,
        call: IncomingVoIPCall
    ) -> CloudCallControlEnvelope? {
        let operationKey = "\(call.uuid.uuidString.lowercased()):\(action)"
        let identity: CloudCallControlOperationIdentity
        if let existing = controlOperations[operationKey] {
            identity = existing
        } else {
            let commandID = UUID().uuidString.lowercased()
            identity = CloudCallControlOperationIdentity(
                commandID: commandID,
                traceID: String(commandID.prefix(8))
            )
            controlOperations[operationKey] = identity
        }
        var envelope = CloudCallControlEnvelope(
            action: action,
            callID: call.callID,
            callUUID: call.uuid.uuidString.lowercased(),
            generation: call.generation,
            commandID: identity.commandID,
            traceID: identity.traceID
        )
        envelope.agentID = call.agentID
        if action == "answer" {
            envelope.audioBufferVersion = 1
            envelope.audioBufferMode = jitterBuffer.policy.mode.rawValue
            envelope.audioBufferMilliseconds = jitterBuffer.policy.milliseconds
        }
        return envelope
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            self?.muted = muted
            self?.encoder?.setMuted(muted)
        }
    }

    private var receiveOnly = false
    private var captureInstalled = false
    func startAudio(receiveOnly: Bool = false) throws {
        try queue.sync {
            if self.receiveOnly != receiveOnly { stopAudioLocked() }
            self.receiveOnly = receiveOnly
            try startAudioLocked()
        }
    }

    private func startAudioLocked() throws {
        guard !stopped, voice?.authenticated == true else { throw VoiceError.invalid }
        if engine?.isRunning == true { return }
        // A foreground/health retry can win the race with a route notification.
        // Dispose its stopped graph and pending recovery before replacing it.
        if engine != nil { stopAudioLocked() }
        if !receiveOnly {
        if #available(iOS 17.0, *) {
            guard AVAudioApplication.shared.recordPermission == .granted else {
                throw IPhoneCloudCallError.microphonePermissionDenied
            }
        } else if AVAudioSession.sharedInstance().recordPermission != .granted {
            throw IPhoneCloudCallError.microphonePermissionDenied
        }

        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let encoder = IPhoneCloudVoicePCMEncoder()
        encoder.setMuted(muted)
        engine.attach(player)
        guard let playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 8_000,
            channels: 1,
            interleaved: false
        ) else { throw IPhoneCloudCallError.invalidAudioFormat }
        // Configure VoiceProcessingIO before wiring playback; it replaces IO nodes.
        if !receiveOnly { try engine.inputNode.setVoiceProcessingEnabled(true) }
        try CallAudioGraph.connectPlayback(player, engine: engine, format: playbackFormat)

        if !receiveOnly {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate >= 8_000 else {
            throw IPhoneCloudCallError.microphoneUnavailable
        }
        let generation = uplinkGeneration
        try CallAudioGraph.installCapture(input, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let pcm = encoder.encode(buffer)
            if !pcm.isEmpty { enqueueUplink(pcm, generation: generation) }
        }
        captureInstalled = true
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            if captureInstalled { engine.inputNode.removeTap(onBus: 0); captureInstalled = false }
            player.stop()
            engine.stop()
            throw error
        }
        player.play()
        self.engine = engine
        self.player = player
        self.encoder = encoder
        audioRecoveryDesired = true
        outputRouteSignature = currentOutputRouteSignature()
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
                self?.queue.async { [weak self, weak engine] in
                    guard let self, let engine, self.engine === engine, self.audioRecoveryDesired else { return }
                    self.routeRecovery.request()
                }
            }
        if !receiveOnly {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.pumpUplink() }
        uplinkTimer = timer
        timer.resume()
        }
        let playbackTimer = DispatchSource.makeTimerSource(queue: queue)
        playbackTimer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
        playbackTimer.setEventHandler { [weak self] in self?.drainPlayback() }
        self.playbackTimer = playbackTimer
        playbackTimer.resume()
    }

    func stopAudio() { queue.sync { stopAudioLocked() } }

    private func stopAudioLocked(invalidateRecovery: Bool = true) {
        if invalidateRecovery {
            audioRecoveryDesired = false
            routeRecovery.invalidate()
        }
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        playbackGeneration = UUID()
        uplinkGeneration = UUID()
        uplinkTimer?.cancel()
        uplinkTimer = nil
        playbackTimer?.cancel()
        playbackTimer = nil
        uplinkSender = CloudPCMUplinkSendQueue()
        uplinkBuffer.removeAll(keepingCapacity: false)
        if captureInstalled { engine?.inputNode.removeTap(onBus: 0) }
        captureInstalled = false
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        encoder = nil
        playbackWindow = CloudPCMPlaybackWindow()
        jitterBuffer.reset()
        downlinkSequence = 0
        receivedDownlink = false
        lastQualityTraceAt = 0
    }

    @MainActor
    func stop() {
        permissionLock.withLock { permittedID = nil }
        queue.sync {
            connectionID = UUID()
            controlOperations.removeAll(keepingCapacity: false)
            closeMedia(.normalClosure)
        }
    }

    private func receiveNext(_ socket: any CloudMediaSocket) {
        socket.receive { [weak self, weak socket] result in
            guard let self, let socket else { return }
            queue.async {
                guard !self.stopped, self.webSocket === socket,
                      self.isCurrentConnection(self.connectionID) else { return }
                switch result {
                case let .success(.data(data)):
                    guard let pcm = try? self.voice?.open(data) else { self.failVoice(); return }
                    self.schedulePlayback(pcm)
                    self.receiveNext(socket)
                case let .success(.string(text)):
                    do { try self.consumeControl(text) }
                    catch { self.failVoice(); return }
                    if !self.stopped { self.receiveNext(socket) }
                case .success:
                    self.receiveNext(socket)
                case .failure:
                    self.lostConnection()
                }
            }
        }
    }

    private func closeMedia(_ code: URLSessionWebSocketTask.CloseCode) {
        stopped = true
        pendingPing?.resume(throwing: IPhoneCloudCallError.connectionClosed)
        pendingPing = nil
        voice = nil
        voiceAnswer = nil
        stopAudioLocked()
        webSocket?.cancel(with: code, reason: nil)
        webSocket = nil
        relayLease?.close()
        relayLease = nil
    }

    private func lostConnection() {
        guard !stopped else { return }
        closeMedia(.goingAway)
        onConnectionLost?(connectionID)
    }

    private func failVoice() {
        guard !stopped else { return }
        closeMedia(.policyViolation)
        onVoiceFailure?(connectionID)
    }

    private var lastSignal: UInt64 = 0

    private func consumeControl(_ wire: String) throws {
        guard let voice, let record = try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String:Any] else {
            throw VoiceError.invalid
        }
        if let event = record["event"] as? String {
            // Transport hints can revoke an existing connection, never transition a call.
            if record["role"] as? String == "agent", ["peer_connected","peer_disconnected"].contains(event),
               voice.hasChallenge { lostConnection() }
            return
        }
        guard let box = record["box"] as? String else { throw VoiceError.invalid }
        let inner = try voice.binding.cloud().open("signal", voice.call.uuid.uuidString.lowercased(), box, age: 30)
        guard let seq = inner["sequence"] as? UInt64, seq > lastSignal,
              inner["client"] as? String == voice.clientNonce.voiceEncoded ||
                (inner["status"] as? String == "agent_ready" && !voice.hasChallenge) else { return }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: inner), as: UTF8.self)
        guard let control = try CloudPCMControlMessage.decode(text),
              control.exactlyMatches(callID: voice.call.id, uuid: voice.call.uuid, generation: voice.call.generation)
        else { throw VoiceError.invalid }
        lastSignal = seq
        switch control.status {
        case "answer_unavailable" where !voice.authenticated && !voice.call.outgoing &&
            control.identifiesAnswer(callID: voice.call.id, uuid: voice.call.uuid, generation: voice.call.generation):
            // Do not read another challenge while the refusal is in transit to the main actor.
            closeMedia(.normalClosure)
        case "voice_error": throw VoiceError.invalid
        case "voice_challenge", "answer_ok", "active":
            guard control.exactlyMatches(callID: voice.call.id, uuid: voice.call.uuid, generation: voice.call.generation),
                  let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw VoiceError.invalid
            }
            let mac = fields["voice_mac"] as? String
            if control.status == "voice_challenge" {
                guard let voiceAnswer else { throw VoiceError.invalid }
                let answer = try voice.prove(voiceAnswer, fields: fields)
                if !voice.authenticated { sendProof(answer) }
                return
            }
            if control.status == "answer_ok" { try voice.acknowledge(mac) }
            else { try voice.checkActive(mac) }
        case "agent_ready" where voice.hasChallenge,
             "peer_disconnected" where control.role == "agent" && voice.hasChallenge:
            // The Android socket changed independently. Rebuild both challenges and drop old audio.
            lostConnection()
            return
        case "early_media", "early_media_ready_v1", "pcm_first_frame", "pcm_stats":
            guard voice.authenticated else { return }
        default: break
        }
        onControl?(control, connectionID)
    }

    private func enqueueUplink(_ data: Data, generation: UUID) {
        let capturedAt = ProcessInfo.processInfo.systemUptime
        queue.async { [weak self] in
            guard let self, !stopped, !receiveOnly, uplinkGeneration == generation else { return }
            uplinkBuffer.append(data)
            while uplinkBuffer.count >= 320 {
                let frame = Data(uplinkBuffer.prefix(320))
                uplinkBuffer.removeFirst(320)
                uplinkSender.enqueue(frame, at: capturedAt)
            }
            if uplinkBuffer.count > 2_560 {
                uplinkBuffer = Data(uplinkBuffer.suffix(320))
            }
        }
    }

    private func pumpUplink() {
        guard !stopped, !receiveOnly, let socket = webSocket else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastQualityTraceAt >= 5 {
            lastQualityTraceAt = now
            let fields = [
                "tx_queue": String(uplinkSender.pendingPackets),
                "tx_drop": String(uplinkSender.droppedPackets),
                "rx_queue": String(jitterBuffer.bufferedFrameCount),
                "rx_target_ms": String(jitterBuffer.targetFrameCount * 20),
                "rx_drop": String(jitterBuffer.droppedFrameCount),
                "underruns": String(jitterBuffer.underrunCount),
                "concealed": String(jitterBuffer.concealedFrameCount),
            ]
            Task {
                await AgentVerboseTraceRecorder.shared.recordEvent(
                    source: "APP", category: "cloud-call-audio", phase: "quality",
                    title: "云端 PCM 缓冲统计", detail: "", fields: fields, isFailure: false
                )
            }
        }
        if let inFlight = uplinkSender.inFlightAt, now - inFlight >= 6 {
            lostConnection()
            return
        }
        guard let frame = uplinkSender.next(at: now) else { return }
        let generation = uplinkGeneration
        guard let ciphertext = try? voice?.seal(frame) else { failVoice(); return }
        submit(.data(ciphertext), to: socket) { [weak self, weak socket] error in
            guard let self, let socket else { return }
            self.queue.async {
                guard !self.stopped, self.webSocket === socket,
                      self.uplinkGeneration == generation else { return }
                guard error == nil else {
                    self.lostConnection()
                    return
                }
                self.uplinkSender.complete()
                self.onUplinkFrame?(frame.count, Self.peak(of: frame), self.connectionID)
            }
        }
    }

    private func schedulePlayback(_ pcm: Data) {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 320) else { return }
        receivedDownlink = true
        let droppedBefore = jitterBuffer.droppedFrameCount
        let now = Date(timeIntervalSince1970: ProcessInfo.processInfo.systemUptime)
        for offset in stride(from: 0, to: pcm.count, by: 320) {
            jitterBuffer.enqueue(sequence: downlinkSequence,
                                 pcm: Data(pcm[offset..<(offset + 320)]), arrivedAt: now)
            downlinkSequence &+= 1
        }
        onDownlinkFrame?(pcm.count, Self.peak(of: pcm),
                         jitterBuffer.bufferedFrameCount + playbackWindow.scheduledPackets,
                         Int(jitterBuffer.droppedFrameCount - droppedBefore), connectionID)
    }

    private func drainPlayback() {
        guard isCurrentConnection(connectionID), let player, engine?.isRunning == true else { return }
        let ready = jitterBuffer.dequeue(maxFrames: playbackWindow.availablePackets)
        for frame in ready { schedulePacket(frame.pcm, player: player) }
        if !ready.isEmpty, !player.isPlaying { player.play() }
    }

    private func schedulePacket(_ pcm: Data, player: AVAudioPlayerNode) {
        let frames = pcm.count / 2
        guard
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: 8_000,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(frames)
              ), let output = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for frame in 0..<frames {
                let bits = UInt16(bytes[frame * 2]) | UInt16(bytes[frame * 2 + 1]) << 8
                output[frame] = Float(Int16(bitPattern: bits)) / 32_768
            }
        }
        playbackWindow.schedulePacket()
        let generation = playbackGeneration
        player.scheduleBuffer(buffer, completionCallbackType: CloudPCMPlaybackWindow.completionType) { [weak self] _ in
            self?.queue.async {
                guard let self, self.playbackGeneration == generation else { return }
                self.playbackWindow.didRenderPacket()
                self.onDownlinkPlayback?(self.connectionID)
                // Only the playout clock consumes the jitter buffer. A callback/network
                // burst must not drain the reserve or prematurely declare an underrun.
            }
        }
    }

    private static func peak(of pcm: Data) -> Int {
        pcm.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var peak = 0
            var offset = 0
            while offset + 1 < bytes.count {
                let bits = UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
                let sample = Int(Int16(bitPattern: bits))
                peak = max(peak, sample == -32_768 ? 32_768 : abs(sample))
                offset += 2
            }
            return peak
        }
    }
}

struct CloudPCMResampler {
    private var samples: [Float] = []
    private var position = 0.0
    private var sampleRate = 0.0

    mutating func encode(samples input: [Float], sampleRate rate: Double, muted: Bool) -> Data {
        guard !input.isEmpty, rate >= 8_000 else { return Data() }
        if sampleRate != rate {
            sampleRate = rate
            samples.removeAll(keepingCapacity: true)
            position = 0
        }
        samples.append(contentsOf: input)
        let step = rate / 8_000
        var output = Data()
        output.reserveCapacity(input.count / max(1, Int(step)) * 2 + 4)
        while position + 1 < Double(samples.count) {
            let index = Int(position)
            let fraction = Float(position - Double(index))
            let value = samples[index] + (samples[index + 1] - samples[index]) * fraction
            let scaled = muted ? Int16(0) : Int16(max(-1, min(1, value)) * 32_767)
            var littleEndian = scaled.littleEndian
            withUnsafeBytes(of: &littleEndian) { output.append(contentsOf: $0) }
            position += step
        }
        let consumed = max(0, min(Int(position), samples.count - 1))
        if consumed > 0 {
            samples.removeFirst(consumed)
            position -= Double(consumed)
        }
        if samples.count > Int(rate) {
            samples = Array(samples.suffix(max(2, Int(rate / 10))))
            position = 0
        }
        return output
    }
}

private final class IPhoneCloudVoicePCMEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private var resampler = CloudPCMResampler()
    private var muted = false

    func setMuted(_ muted: Bool) {
        lock.lock(); self.muted = muted; lock.unlock()
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> Data {
        guard let channel = buffer.floatChannelData?[0] else { return Data() }
        let input = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let rate = buffer.format.sampleRate
        lock.lock()
        defer { lock.unlock() }
        return resampler.encode(samples: input, sampleRate: rate, muted: muted)
    }
}
