import XCTest
import GoConnectCore
@testable import GoConnect

@MainActor
final class SharedUsageRefreshTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let sample = "estimated=1; total=200; upload=10; download=15; updated=1800000000"

    private func fixture(_ fetch: @escaping SharedUsageRefresh.Fetch) throws -> AppStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(dataDirectory: directory, refreshRuntime: false,
                             usageRefresh: SharedUsageRefresh(defaults: nil, fetch: fetch))
        let node = SubscriptionNode(name: "Node", type: "hysteria2", proxy: [:])
        let source = Subscription(payload: SubscriptionPayload(
            name: "Test", url: "https://example.invalid/sub", nodes: [node],
            updated: Int64(now.timeIntervalSince1970) - 60,
            userInfo: "estimated=1; total=200; upload=1; download=2; updated=1799999940"))
        store.subscriptions = [source]
        store.configuration.connections[0].subscription = SubscriptionSelection(subscriptionID: source.id, nodeName: node.name)
        try store.subscriptionFile.save(store.subscriptions)
        return store
    }

    func testIntervalPersistsAndInvalidPreferencesStayOff() throws {
        let name = "SharedUsageTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let refresh = SharedUsageRefresh(defaults: defaults)
        XCTAssertEqual(refresh.interval, .off)
        XCTAssertEqual(SharedUsageInterval.allCases.map(\.rawValue), [0, 1, 5, 10, 15, 30, 60])
        refresh.select(.fifteen)
        XCTAssertEqual(SharedUsageRefresh(defaults: defaults).interval, .fifteen)
        refresh.select(.off)
        XCTAssertEqual(SharedUsageRefresh(defaults: defaults).interval, .off)
        defaults.set(-1, forKey: SharedUsageRefresh.preferenceKey)
        XCTAssertEqual(SharedUsageRefresh(defaults: defaults).interval, .off)
    }

    func testDueRefreshIsSingleFlightAndOnlyUpdatesQuota() async throws {
        var calls = 0
        let store = try fixture { [sample] request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "HEAD")
            XCTAssertEqual(request.url?.absoluteString, "https://example.invalid/sub")
            XCTAssertNil(request.httpBody)
            return sample
        }
        store.phase = "connected"
        let refresh = store.usageRefresh
        let original = store.subscriptions[0]
        let config = store.configuration
        refresh.tick(store, now: now)
        XCTAssertNil(refresh.pending)
        refresh.select(.minute)
        refresh.tick(store, now: now.addingTimeInterval(-1))
        XCTAssertNil(refresh.pending)
        refresh.tick(store, now: now)
        refresh.tick(store, now: now)
        await refresh.pending?.value
        XCTAssertEqual(calls, 1)
        let saved = try XCTUnwrap(store.subscriptionFile.load().first)
        XCTAssertEqual(saved, store.homeUsageSubscription)
        XCTAssertEqual(saved.quota?.remaining, 175)
        XCTAssertEqual(saved.payload.usageTimestamp, Int64(now.timeIntervalSince1970))
        XCTAssertEqual(saved.payload.updated, original.payload.updated)
        XCTAssertEqual(saved.payload.nodes, original.payload.nodes)
        XCTAssertEqual(store.configuration, config)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertFalse(store.subscriptionWorking)
        refresh.tick(store, now: now.addingTimeInterval(59))
        XCTAssertNil(refresh.pending)
        refresh.tick(store, now: now.addingTimeInterval(61))
        await refresh.pending?.value
        XCTAssertEqual(calls, 2)
    }

    func testFailureAndInvalidOrStaleHeadersKeepLastGoodEstimate() async throws {
        var calls = 0
        let store = try fixture { _ in calls += 1; throw URLError(.timedOut) }
        let refresh = store.usageRefresh
        refresh.select(.minute)
        let original = store.subscriptions[0]
        refresh.tick(store, now: now)
        await refresh.pending?.value
        XCTAssertEqual(refresh.failedSourceID, original.id)
        refresh.tick(store, now: now.addingTimeInterval(55))
        XCTAssertEqual(calls, 1)
        XCTAssertNil(refresh.pending)
        XCTAssertEqual(try store.subscriptionFile.load(), [original])
        for bad in ["", "total=200; download=12; upload=8", sample + "; stale=1",
                    sample + "; updated=1", sample + "; auth_required=1", sample + "; download=-1",
                    "estimated=1; upload=7; total=100", String(repeating: "x", count: 4100) + sample] {
            var copy = original
            XCTAssertFalse(copy.applySharedUsage(bad, at: now))
            XCTAssertEqual(copy, original)
        }
    }

    func testDisabledOrChangedSourceCannotAcceptLateResponse() async throws {
        for change in ["off", "removed", "manual", "installation", "external"] {
            var continuation: CheckedContinuation<String, Never>?
            let store = try fixture { _ in await withCheckedContinuation { continuation = $0 } }
            let refresh = store.usageRefresh
            refresh.select(.minute)
            let previous = store.subscriptions
            refresh.tick(store, now: now)
            let task = try XCTUnwrap(refresh.pending)
            XCTAssertTrue(store.updateSafetyState.isUpdatingSubscriptions)
            for _ in 0..<100 where continuation == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
            let response = try XCTUnwrap(continuation)
            switch change {
            case "off": refresh.select(.off)
            case "removed": store.subscriptions.removeAll()
            case "manual": store.subscriptionWorking = true
            case "installation": store.updateOperationBlocked = true
            default: try store.subscriptionFile.save([])
            }
            response.resume(returning: sample)
            await task.value
            XCTAssertEqual(store.subscriptions, change == "removed" ? [] : previous)
            XCTAssertEqual(try store.subscriptionFile.load(), change == "external" ? [] : previous)
        }
    }

    func testNoRequestsForOrdinarySubscriptionsOrDuringMaintenance() throws {
        let store = try fixture { _ in XCTFail("Unexpected request"); return "" }
        let refresh = store.usageRefresh
        refresh.select(.minute)
        store.phase = "serviceMaintenance"
        refresh.tick(store, now: now)
        XCTAssertNil(refresh.pending)
        store.phase = "idle"
        store.subscriptions[0].payload.userInfo = "total=100; upload=3; download=4"
        try store.subscriptionFile.save(store.subscriptions)
        refresh.tick(store, now: now.addingTimeInterval(120))
        XCTAssertNil(refresh.pending)
    }
}
