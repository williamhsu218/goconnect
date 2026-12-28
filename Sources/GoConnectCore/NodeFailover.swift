import Foundation

/// Consent belongs to one saved line and one exact pair of node configurations.
/// Never copy node payloads or subscription credentials into configuration.json.
public struct NodeFailoverPreference: Codable, Equatable, Sendable {
    public let subscriptionID: UUID
    public let primaryKey: String
    public let backupName: String
    public let backupKey: String

    public init(subscriptionID: UUID, primaryKey: String, backupName: String, backupKey: String) {
        self.subscriptionID = subscriptionID
        self.primaryKey = primaryKey
        self.backupName = backupName
        self.backupKey = backupKey
    }
}

/// The route supervisor already requires two consecutive bad samples to
/// publish degraded/proxy_path. A single target failure is insufficient.
public struct NodeFailoverMonitor: Sendable {
    private var lastSample: Int64 = 0
    private var retryAt: Int64 = 0
    public private(set) var attempted = false
    public init() {}

    public static func isConfirmedFailure(_ sample: NetworkPathHealth?, now: Int64) -> Bool {
        guard let sample, sample.state == "degraded", sample.issue == "proxy_path",
              sample.directHTTPS.result == "ok", sample.sampledAt > 0, sample.sampledAt <= now,
              now - sample.sampledAt <= 35_000 else { return false }
        let failures: Set<String> = ["connect", "tls", "response", "timeout"]
        return [sample.proxyHTTPS, sample.proxyDoH].allSatisfy { leg in
            failures.contains(leg.result) && !(leg.attempts ?? []).contains { ($0.httpStatus ?? 0) > 0 }
        }
    }

    public mutating func beginCheck(_ sample: NetworkPathHealth?, now: Int64) -> Bool {
        guard !attempted, let sample, sample.sampledAt > lastSample, now >= retryAt,
              Self.isConfirmedFailure(sample, now: now) else { return false }
        lastSample = sample.sampledAt
        retryAt = now + 90_000
        return true
    }

    /// Never cycle between endpoints. Explicit connection starts get a new monitor.
    public mutating func markAttempt() { attempted = true }
}
