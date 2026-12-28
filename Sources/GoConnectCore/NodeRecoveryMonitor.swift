/// One renewal per outage. A new outage becomes eligible only after an
/// observed recovery, five minutes of cooldown and a new run of failures.
/// Older supervisors without timing and streak information cannot opt in.
public struct NodeRecoveryMonitor: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, reloading, verifying(since: Int64)
    }
    public private(set) var phase = Phase.idle
    public private(set) var attempts = 0
    private var lastAttempt: Int64?
    private var lastHealthy: Int64?
    private var triggeringSample: UInt64 = 0
    public var pending: Bool { phase != .idle }
    public init() {}

    public mutating func begin(_ sample: NetworkPathHealth?, now: Int64) -> Bool {
        guard !pending, attempts < 2,
              let sample, NodeFailoverMonitor.isConfirmedFailure(sample, now: now),
              let id = sample.sampleID, id > triggeringSample,
              let start = sample.startedAt, start > 0, start <= sample.sampledAt,
              (sample.consecutiveFailures ?? 0) >= 3
        else { return false }
        if let lastAttempt {
            guard let lastHealthy, lastHealthy > lastAttempt, start > lastHealthy,
                  now - lastAttempt >= 300_000 else { return false }
        }
        triggeringSample = id
        lastAttempt = now
        attempts += 1
        phase = .reloading
        return true
    }

    public mutating func acknowledged(now: Int64) {
        guard phase == .reloading else { return }
        phase = .verifying(since: now)
    }

    /// Ignore in-flight pre-renewal samples, including a slow success
    /// whose completion timestamp happens to fall after the controller ACK.
    public mutating func observe(_ sample: NetworkPathHealth?, now: Int64) -> Bool? {
        guard let sample, let start = sample.startedAt, start > 0, start <= sample.sampledAt,
              sample.sampledAt <= now, now - sample.sampledAt <= 35_000,
              let id = sample.sampleID, id > triggeringSample else { return nil }
        let ok = sample.state == "reachable" && sample.proxyHTTPS.result == "ok" && sample.proxyDoH.result == "ok"
        if phase == .idle, ok { lastHealthy = sample.sampledAt }
        guard case let .verifying(since) = phase, start > since else { return nil }
        if ok { lastHealthy = sample.sampledAt }
        phase = .idle
        return ok
    }

    public mutating func cancel() { phase = .idle }
}
