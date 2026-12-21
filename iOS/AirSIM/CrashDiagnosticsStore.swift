import Foundation
import MetricKit

/// Only count MetricKit reports in memory. No stack or payload is persisted or forwarded.
final class CrashDiagnosticsStore: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashDiagnosticsStore()
    private let lock = NSLock()
    private var started = false
    private var crashCount = 0

    private override init() { super.init() }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let crashes = payloads.filter { !($0.crashDiagnostics?.isEmpty ?? true) }
        guard !crashes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        crashCount += crashes.count
    }

    func recent() -> String {
        lock.lock()
        defer { lock.unlock() }
        return crashCount == 0 ? "" : "crash_reports=\(crashCount)"
    }
}
