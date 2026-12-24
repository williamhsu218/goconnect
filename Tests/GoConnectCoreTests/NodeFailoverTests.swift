import Foundation
import XCTest
@testable import GoConnectCore

final class NodeFailoverTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000

    private func sample() -> NetworkPathHealth {
        NetworkPathHealth(state: "degraded", issue: "proxy_path", sampledAt: now,
                          proxyHTTPS: .init(result: "connect", durationMs: 700),
                          proxyDoH: .init(result: "timeout", durationMs: 3000),
                          directHTTPS: .init(result: "ok", durationMs: 500))
    }

    func testOnlyConfirmedRecentDualFailureWithOriginalNetworkUpIsEligible() {
        let valid = sample()
        XCTAssertTrue(NodeFailoverMonitor.isConfirmedFailure(valid, now: now))
        XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(nil, now: now))
        XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(valid, now: now - 1))
        XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(valid, now: now + 35_001))
        for state in ["checking", "reachable", "unknown"] {
            var value = valid
            value.state = state
            XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(value, now: now))
        }
        for issue in ["network", "unstable", "proxy_doh", "proxy_https"] {
            var value = valid
            value.issue = issue
            XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(value, now: now))
        }
        for result in ["ok", "unavailable", "", "unknown"] {
            var https = valid, dns = valid
            https.proxyHTTPS.result = result
            dns.proxyDoH.result = result
            XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(https, now: now))
            XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(dns, now: now))
        }
        var offline = valid
        offline.directHTTPS.result = "timeout"
        XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(offline, now: now))
    }

    func testProbesAreRateLimitedAndSwitchIsNeverRepeatedInThisSession() {
        var monitor = NodeFailoverMonitor()
        var value = sample()
        XCTAssertTrue(monitor.beginCheck(value, now: now))
        XCTAssertFalse(monitor.beginCheck(value, now: now))
        value.sampledAt += 89_999
        XCTAssertFalse(monitor.beginCheck(value, now: value.sampledAt))
        value.sampledAt += 1
        XCTAssertTrue(monitor.beginCheck(value, now: value.sampledAt))
        monitor.markAttempt()
        value.sampledAt += 180_000
        XCTAssertFalse(monitor.beginCheck(value, now: value.sampledAt))
        monitor = NodeFailoverMonitor()
        XCTAssertTrue(monitor.beginCheck(value, now: value.sampledAt))
    }

    func testOlderFilesStayOptedOutAndCopiesRequireFreshBackupConsent() throws {
        var line = SavedConnection(routingMode: .global)
        line.directAppDNS = true
        line.failover = .init(subscriptionID: UUID(), primaryKey: "one", backupName: "other", backupKey: "two")
        XCTAssertFalse(line.usesDirectAppDNS)
        line.excludedApplications = [.init(name: "sample", bundleID: "test.app", path: "/Applications/Example.app")]
        XCTAssertTrue(line.usesDirectAppDNS)
        line.routingMode = .whitelist
        XCTAssertFalse(line.usesDirectAppDNS)
        let copy = ConnectionDraft(copying: line)
        XCTAssertNil(copy.connection.failover)
        XCTAssertTrue(copy.connection.directAppDNS)
        let data = try JSONEncoder().encode(line)
        XCTAssertEqual(try JSONDecoder().decode(SavedConnection.self, from: data), line)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "directAppDNS")
        legacy.removeValue(forKey: "failover")
        let decoded = try JSONDecoder().decode(SavedConnection.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.failover)
        XCTAssertFalse(decoded.directAppDNS)
    }
}
