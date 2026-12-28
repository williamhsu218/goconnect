import XCTest
@testable import GoConnectCore

final class NodeRecoveryTests: XCTestCase {
    let now: Int64 = 1_800_000_000_000

    private func sample(_ id: UInt64, _ at: Int64, ok: Bool = false) -> NetworkPathHealth {
        NetworkPathHealth(state: ok ? "reachable" : "degraded", issue: ok ? nil : "proxy_path", sampledAt: at,
                          proxyHTTPS: .init(result: ok ? "ok" : "tls", durationMs: 90),
                          proxyDoH: .init(result: ok ? "ok" : "response", durationMs: 75),
                          directHTTPS: .init(result: "ok", durationMs: 25), sampleID: id,
                          startedAt: at - 100, consecutiveFailures: ok ? nil : 3)
    }

    func testOnlyRecentRepeatedDualOutagesAreEligible() throws {
        let refused: [(inout NetworkPathHealth) -> Void] = [
            { $0.state = "checking" }, { $0.issue = "unstable" }, { $0.issue = "proxy_doh" },
            { $0.issue = "probe_incomplete" }, { $0.issue = "probe_response" },
            { $0.consecutiveFailures = 2 }, { $0.consecutiveFailures = nil },
            { $0.proxyHTTPS.result = "ok" }, { $0.proxyDoH.result = "http_status" },
            { $0.directHTTPS.result = "connect" }, { $0.startedAt = nil }, { $0.sampleID = nil },
            { $0.sampledAt += 1 }, { $0.sampledAt -= 35_001; $0.startedAt = $0.sampledAt - 50 }
        ]
        var monitor = NodeRecoveryMonitor()
        for change in refused {
            var bad = sample(1, now)
            change(&bad)
            XCTAssertFalse(monitor.begin(bad, now: now))
        }
        var responded = sample(1, now)
        responded.proxyHTTPS.attempts = try JSONDecoder().decode([NetworkProbeAttempt].self, from: Data(
            #"[{"probeTarget":"cloudflare","reason":"http_status","httpStatus":429},{"probeTarget":"google","reason":"tls"}]"#.utf8))
        XCTAssertFalse(NodeFailoverMonitor.isConfirmedFailure(responded, now: now))
        XCTAssertFalse(monitor.begin(responded, now: now))
        XCTAssertEqual(monitor.attempts, 0)
        XCTAssertTrue(monitor.begin(sample(1, now), now: now))
    }

    func testOnlyPostAcknowledgementSampleConfirmsAndCooldownCapsAttempts() {
        var monitor = NodeRecoveryMonitor()
        XCTAssertTrue(monitor.begin(sample(3, now), now: now))
        XCTAssertNil(monitor.observe(sample(4, now + 101, ok: true), now: now + 101))
        monitor.acknowledged(now: now + 150)
        XCTAssertNil(monitor.observe(sample(5, now + 160, ok: true), now: now + 160))
        XCTAssertTrue(monitor.pending)
        XCTAssertEqual(monitor.observe(sample(6, now + 260, ok: true), now: now + 260), true)
        XCTAssertFalse(monitor.pending)
        XCTAssertFalse(monitor.begin(sample(7, now + 299_999), now: now + 299_999))
        XCTAssertTrue(monitor.begin(sample(8, now + 300_000), now: now + 300_000))
        monitor.acknowledged(now: now + 300_100)
        XCTAssertEqual(monitor.observe(sample(9, now + 310_000, ok: true), now: now + 310_000), true)
        XCTAssertFalse(monitor.begin(sample(10, now + 700_000), now: now + 700_000))
        XCTAssertEqual(monitor.attempts, 2)
    }

    func testNoLoopWhileUnhealthyEvenAfterCancellationOrCooldown() {
        for cancelled in [true, false] {
            var monitor = NodeRecoveryMonitor()
            XCTAssertTrue(monitor.begin(sample(1, now), now: now))
            if cancelled {
                monitor.cancel()
                monitor.acknowledged(now: now + 1)
            } else {
                monitor.acknowledged(now: now + 1)
                XCTAssertEqual(monitor.observe(sample(2, now + 200), now: now + 200), false)
            }
            XCTAssertFalse(monitor.pending)
            XCTAssertFalse(monitor.begin(sample(3, now + 600_000), now: now + 600_000))
        }
    }

    func testSlowRetriesAndTransientFailuresDoNotWarn() {
        var health = sample(1, now, ok: true)
        health.quality = "slow"
        XCTAssertTrue(health.diagnosticDetail?.contains("较慢") == true)
        health.quality = "fallback"
        health.recovery = "transient"
        XCTAssertNil(health.warningTitle)
        XCTAssertNil(health.statusDetail)
        XCTAssertTrue(health.diagnosticDetail?.contains("备用目标") == true)
        XCTAssertTrue(health.diagnosticDetail?.contains("复测") == true)
        health.state = "degraded"
        health.issue = "probe_response"
        XCTAssertEqual(health.warningTitle, "检测站点响应异常")
    }
}
