import XCTest
import GoConnectCore
@testable import GoConnect

final class SubscriptionQuotaTests: XCTestCase {
    func testRemainingAndStaleMetadataWithoutOverflow() {
        let value = Subscription(payload:SubscriptionPayload(name:"quota",url:"https://example.invalid/sub",nodes:[],updated:1,userInfo:"upload=10; download=20; total=100; updated=123; stale=1"))
        XCTAssertEqual(value.quotaValues["updated"],123)
        XCTAssertEqual(value.quotaValues["stale"],1)
        XCTAssertTrue(value.quotaText?.contains("剩余") == true)
        var overflow=value; overflow.payload.userInfo="upload=9223372036854775807; download=30; total=100"
        XCTAssertNotNil(overflow.quotaText)
    }
    func testExpiredAuthorizationMetadataSurvivesSubscriptionParsing() {
        let value = Subscription(payload:SubscriptionPayload(name:"quota",url:"https://example.invalid/sub",nodes:[],updated:1,userInfo:"upload=0; download=100; total=1024; updated=123; stale=1; auth_required=1"))
        XCTAssertEqual(value.quotaValues["auth_required"],1)
        XCTAssertEqual(value.quotaValues["download"],100)
    }

    func testSharedEstimateRefreshPersistsWithoutChangingSelection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SubscriptionLibrary(url: directory.appendingPathComponent("subscriptions.json"))
        let node = SubscriptionNode(name: "One", type: "hysteria2", proxy: [:])
        var subscription = Subscription(payload: SubscriptionPayload(
            name: "Shared", url: "https://example.invalid/sub", nodes: [node], updated: 10, userInfo: ""))
        let selection = SubscriptionSelection(subscriptionID: subscription.id, nodeName: node.name)
        XCTAssertNil(subscription.quota)
        var refreshed = subscription.payload
        refreshed.userInfo = "upload=1073741824; download=536870912; total=1099511627776; estimated=1; since=1798475198; reset=1798732800; updated=1798507565"
        _ = subscription.replaceCatalog(with: refreshed, selections: [selection])
        try library.save([subscription])
        var saved = try XCTUnwrap(library.load().first)
        XCTAssertEqual(saved.node(for: selection), node)
        let quota = try XCTUnwrap(saved.quota)
        XCTAssertTrue(quota.estimated)
        XCTAssertEqual(quota.remainingText, "剩余 1022.50 GiB")
        XCTAssertTrue(quota.summary.contains("12月29日 00:26 起算"))
        XCTAssertTrue(quota.summary.contains("1月1日 00:00 重置"))
        XCTAssertFalse(quota.summary.contains("到期"))
        XCTAssertNil(quota.warning)
        refreshed.userInfo = "upload=0; download=0; total=1099511627776; estimated=1; since=1798732800"
        _ = saved.replaceCatalog(with: refreshed, selections: [selection])
        XCTAssertEqual(saved.quota?.remainingText, "剩余 1024 GiB")
        XCTAssertEqual(saved.quota?.fraction, 0)
        XCTAssertEqual(saved.node(for: selection), node)
    }

    func testMissingInvalidStaleAndOverLimitQuota() throws {
        XCTAssertNil(SubscriptionQuota(values: ["total": 10]))
        XCTAssertNil(SubscriptionQuota(values: ["upload": -1, "total": 10]))
        XCTAssertNil(SubscriptionQuota(values: ["download": 3, "total": 0]))
        let stale = try XCTUnwrap(SubscriptionQuota(values: [
            "upload": .max, "download": 10, "total": 100, "expire": 1798732800, "auth_required": 1]))
        XCTAssertTrue(stale.summary.contains("授权已过期"))
        XCTAssertTrue(stale.summary.contains("到期"))
        XCTAssertFalse(stale.summary.contains("重置"))
        XCTAssertEqual(stale.used, Int64.max)
        XCTAssertEqual(stale.fraction, 1)
        XCTAssertEqual(stale.remaining, 0)
    }

    func testHomeShowsOnlyTheMatchingSharedEstimate() {
        func node(_ port: Double, password: String) -> SubscriptionNode {
            SubscriptionNode(name: "Tokyo", type: "hysteria2", proxy: [
                "server": .string("192.0.2.10"), "port": .number(port), "password": .string(password)])
        }
        let current = node(443, password: "fixture")
        let backup = node(45392, password: "fixture")
        let different = node(443, password: "other")
        let offline = Subscription(payload: SubscriptionPayload(
            name: "Local", url: "local://file/example", nodes: [current, backup], updated: 1, userInfo: ""))
        let online = Subscription(payload: SubscriptionPayload(
            name: "Shared", url: "https://example.invalid/sub", nodes: [current, backup], updated: 2,
            userInfo: "upload=0; download=1; total=20; estimated=1"))
        var unrelated = online
        unrelated.id = UUID()
        unrelated.payload.nodes = [different]
        var regular = online
        regular.id = UUID()
        regular.payload.userInfo = "upload=0; download=1; total=20"
        let catalog = [offline, unrelated, regular, online]
        XCTAssertEqual(Subscription.sharedUsageSource(for: current, selected: online, in: catalog)?.id, online.id)
        XCTAssertEqual(Subscription.sharedUsageSource(for: current, selected: offline, in: catalog)?.id, online.id)
        XCTAssertEqual(Subscription.sharedUsageSource(for: backup, selected: offline, in: catalog)?.id, online.id)
        XCTAssertNil(Subscription.sharedUsageSource(for: current, selected: regular, in: catalog))
        XCTAssertNil(Subscription.sharedUsageSource(for: nil, selected: offline, in: catalog))
        XCTAssertNil(Subscription.sharedUsageSource(for: current, selected: offline, in: [unrelated, regular]))
        unrelated.payload.nodes = [current]
        XCTAssertNil(Subscription.sharedUsageSource(for: current, selected: offline, in: [unrelated, online]))
    }
}
