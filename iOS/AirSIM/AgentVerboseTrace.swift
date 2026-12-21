import Foundation

enum AgentVerboseTraceStage: String, Codable, Sendable {
    case request
    case route
    case response
    case event
    case failure
}

struct AgentVerboseTraceContext: Sendable {
    let id: String
    let method: String
    let path: String
    let startedAt: Date
    let category: String
}

struct AgentVerboseTraceEntry: Codable, Identifiable, Sendable {
    let id: UUID
    let traceID: String
    let timestamp: Date
    let stage: AgentVerboseTraceStage
    let method: String
    let path: String
    let detail: String
    let elapsedMilliseconds: Int?
    let source: String?
    let category: String?
    let fields: [String: String]?
}

struct AgentVerboseRemoteEvent: Sendable {
    let sequence: UInt64
    let timestamp: String
    let category: String
    let direction: String
    let summary: String
    let payload: String
    let fields: [String: String]
}

actor AgentVerboseTraceRecorder {
    static let preferenceKey = "agent_verbose_trace_enabled"
    static let shared = AgentVerboseTraceRecorder(
        initiallyEnabled: UserDefaults.standard.bool(forKey: preferenceKey),
        maxEntries: 1_200,
        persistenceURL: defaultPersistenceURL()
    )

    private var enabled: Bool
    private let maxEntries: Int
    private let persistenceURL: URL?
    private var entries: [AgentVerboseTraceEntry]

    init(initiallyEnabled: Bool, maxEntries: Int, persistenceURL: URL?) {
        enabled = initiallyEnabled
        self.maxEntries = max(1, maxEntries)
        self.persistenceURL = persistenceURL
        let loaded = Self.load(from: persistenceURL)
        entries = loaded.count > self.maxEntries
            ? Array(loaded.suffix(self.maxEntries))
            : loaded
    }

    func isEnabled() -> Bool { enabled }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if persistenceURL != nil {
            UserDefaults.standard.set(enabled, forKey: Self.preferenceKey)
        }
    }

    func begin(method: String, path: String, bodyBytes: Int, category: String = "http") -> AgentVerboseTraceContext? {
        guard enabled else { return nil }
        let context = AgentVerboseTraceContext(
            id: String(UUID().uuidString.prefix(8)).lowercased(),
            method: ["GET","POST","PUT","DELETE"].contains(method.uppercased()) ? method.uppercased() : "REQUEST",
            path: "API",
            startedAt: Date(), category: "http"
        )
        append(
            context,
            stage: .request,
            detail: "发起请求"
        )
        return context
    }

    func recordRoute(_ context: AgentVerboseTraceContext, route: String, attempt: Int, error: String? = nil) {
        guard enabled else { return }
        append(context, stage: .route, detail: error == nil ? "选择线路" : "线路不可用")
    }

    func finish(_ context: AgentVerboseTraceContext, statusCode: Int, responseBytes: Int) {
        guard enabled else { return }
        append(
            context,
            stage: .response,
            detail: (100...599).contains(statusCode) ? "HTTP \(statusCode)" : "HTTP",
            elapsedMilliseconds: elapsed(from: context)
        )
        persist()
    }

    func fail(_ context: AgentVerboseTraceContext, error: String) {
        guard enabled else { return }
        append(
            context,
            stage: .failure,
            detail: "请求失败",
            elapsedMilliseconds: elapsed(from: context)
        )
        persist()
    }

    func recordEvent(
        source: String,
        category: String,
        phase: String,
        title: String,
        detail: String = "",
        fields: [String: String] = [:],
        isFailure: Bool = false
    ) {
        guard enabled else { return }
        // Only fixed vocabulary reaches the recorder. Inputs may include arbitrary
        // server responses, tokens, routes, caller IDs or SMS bodies.
        let phases = ["media_admission", "engine_ready", "install_tap", "state", "failure",
                      "dial_command", "start", "stop", "connected", "disconnected", "failed"]
        let kind = ["http", "vowlan", "voble", "pushkit", "audio", "call-audio", "relay"]
            .contains(category) ? category : "app"
        entries.append(AgentVerboseTraceEntry(
            id: UUID(), traceID: "--------", timestamp: Date(),
            stage: isFailure ? .failure : .event,
            method: phases.contains(phase) ? phase.uppercased() : "EVENT",
            path: kind == "voble" ? "蓝牙语音" : kind, detail: "",
            elapsedMilliseconds: nil, source: "APP", category: kind, fields: nil))
        trimIfNeeded()
        persist()
    }

    /// Always retain a bounded, non-identifying startup timeline, even when full
    /// request tracing is off. Never accept arbitrary call data through this API.
    func recordAudioStartup(phase: String, elapsedMilliseconds: Int? = nil,
                            rollbackReason: LocalCallAudioRollbackReason? = nil) {
        let allowed: Set<String> = ["answer_observed", "phone_start", "engine_ready",
                                    "agent_register", "agent_ready", "pcm_ready",
                                    "first_downlink", "stopped", "failed", "rollback"]
        guard allowed.contains(phase) else { return }
        var fields = ["phase": phase]
        if phase == "rollback", let rollbackReason { fields["reason"] = rollbackReason.rawValue }
        entries.append(AgentVerboseTraceEntry(
            id: UUID(), traceID: "--------", timestamp: Date(),
            stage: phase == "failed" ? .failure : .event,
            method: "AUDIO", path: "通话音频启动", detail: "",
            elapsedMilliseconds: elapsedMilliseconds.map { max(0, $0) },
            source: "APP", category: "call-audio", fields: fields
        ))
        trimIfNeeded()
        persist()
    }

    func snapshot() -> [AgentVerboseTraceEntry] { entries }

    func recordFailure(category: String, phase: String, error: Error,
                       file: String = #fileID, function: String = #function, line: Int = #line) {
        recordEvent(source: "APP", category: category, phase: phase, title: "链路异常", isFailure: true)
    }

    func clear() {
        entries.removeAll(keepingCapacity: true)
        persist()
    }

    func exportText(agentEvents: [AgentVerboseRemoteEvent]) -> String {
        var lines = [
            "AirSIM Agent Verbose Trace",
            "app_version=\(AppInformation.version)",
            "exported_at=\(Self.iso8601.string(from: Date()))",
            "verbose_enabled=\(enabled)",
            "local_entries=\(entries.count) agent_events=\(agentEvents.count)",
            ""
        ]
        for entry in entries {
            let elapsed = entry.elapsedMilliseconds.map { " duration_ms=\($0)" } ?? ""
            let fields = (entry.fields ?? [:])
                .filter { $0.key != "trace_id" }
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            lines.append(
                "\(Self.iso8601.string(from: entry.timestamp)) [\(entry.source ?? "APP")] " +
                "trace=\(entry.traceID) stage=\(entry.stage.rawValue) " +
                "\(entry.method) \(entry.path)\(elapsed) \(fields) \(entry.detail)"
            )
        }
        return lines.joined(separator: "\n")
    }

    private func append(
        _ context: AgentVerboseTraceContext,
        stage: AgentVerboseTraceStage,
        detail: String,
        elapsedMilliseconds: Int? = nil
    ) {
        entries.append(
            AgentVerboseTraceEntry(
                id: UUID(),
                traceID: context.id,
                timestamp: Date(),
                stage: stage,
                method: context.method,
                path: context.path,
                detail: detail,
                elapsedMilliseconds: elapsedMilliseconds,
                source: nil,
                category: context.category,
                fields: nil
            )
        )
        trimIfNeeded()
    }

    private func elapsed(from context: AgentVerboseTraceContext) -> Int {
        max(0, Int(Date().timeIntervalSince(context.startedAt) * 1_000))
    }

    private func trimIfNeeded() {
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    private func persist() {
        guard let persistenceURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: persistenceURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try PersonalFile(persistenceURL).write(JSONEncoder().encode(entries))
        } catch {
            // Verbose tracing must never block the command it is observing.
        }
    }

    private static func load(from url: URL?) -> [AgentVerboseTraceEntry] {
        guard let url,
              let data = try? PersonalFile(url).read(),
              let decoded = try? JSONDecoder().decode([AgentVerboseTraceEntry].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func defaultPersistenceURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("AirSIM", isDirectory: true)
            .appendingPathComponent("local-timeline-v1.json")
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
