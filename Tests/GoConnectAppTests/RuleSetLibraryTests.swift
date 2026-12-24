import Foundation
import XCTest
@testable import GoConnectCore
@testable import GoConnect

@MainActor
final class RuleSetLibraryTests: XCTestCase {
    private func fixture() throws -> AppStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GoConnect-Library-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(dataDirectory: root, diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("log")),
                             refreshRuntime: false)
        store.configuration.profile.name = "Line One"
        store.configuration.profile.server = "https://vpn.example"
        store.configuration.profile.username = "fixture"
        store.configuration.directDomains = [try DomainRule("manual.example")]
        try store.configuration.add(name: "Line Two", copyCurrent: true)
        try store.file.save(store.configuration)
        return store
    }

    func testLibraryMembershipSharesUpdatesAndKeepsManualRules() throws {
        let store = try fixture()
        let target = RuleSetEditorTarget(store: store, kind: .local)
        let initial = try RuleSetImport(name: "共同直连", source: nil, format: .addresses, input: Data("common.example\n".utf8))
        try store.confirmRuleSet(initial, target: target, enable: true)
        XCTAssertEqual(store.configuration.linesUsing(initial.record.id).count, 1)
        XCTAssertThrowsError(try store.confirmRuleSet(initial, target: target, enable: true))
        let first = store.configuration.connections[0].id
        try store.configuration.select(first)
        try store.file.save(store.configuration)
        XCTAssertNil(try store.file.ruleSetCache.snapshot(for: store.configuration))
        try store.selectRuleSet(initial.record, enabled: true, profile: first)
        let edit = RuleSetEditorTarget(store: store, kind: .local, previous: initial.record)
        XCTAssertThrowsError(try store.deleteRuleSet(edit))
        let updated = try RuleSetImport(name: "新版共同直连", source: nil, format: .addresses, input: Data("next.example\n".utf8),
                                        previous: initial.record, oldData: initial.data)
        try store.confirmRuleSet(updated, target: edit, enable: true)
        var read = try store.file.load()
        XCTAssertEqual(read.linesUsing(updated.record.id).count, 2)
        for line in read.connections {
            try read.select(line.id)
            XCTAssertEqual(try store.file.ruleSetCache.snapshot(for: read)?.data, updated.data)
            XCTAssertEqual(line.directDomains, target.baseline.directDomains)
        }
        XCTAssertThrowsError(try store.file.ruleSetCache.read(initial.record))
        XCTAssertEqual(try store.file.ruleSetCache.read(updated.record), updated.data)
        try store.selectRuleSet(updated.record, enabled: false, profile: first)
        XCTAssertNil(try store.file.ruleSetCache.snapshot(for: store.file.load()))
    }

    func testGrowingSharedSetCanBeDisabledInTheSameSaveWithoutSkippingOtherLineLimits() throws {
        let store = try fixture()
        let start = try RuleSetImport(name: "Shared", source: nil, format: .addresses, input: Data("one.example".utf8))
        try store.confirmRuleSet(start, target: .init(store: store, kind: .local), enable: true)
        let update = try RuleSetImport(name: "Shared", source: nil, format: .addresses,
                                       input: Data("one.example\ntwo.example".utf8), previous: start.record, oldData: start.data)
        // Only membership metadata is needed to bring one line to the quota.
        let large = DirectRuleSet(id: UUID(), name: "Large", source: nil, format: .addresses, updated: 0,
                                  domains: DirectRuleSet.maximumEntries - 1, addresses: 0, bytes: 4_000_000,
                                  digest: String(repeating: "0", count: 64))
        try store.configuration.replaceRuleSet(large, previous: nil)
        try store.configuration.setRuleSet(large.id, enabled: true)
        store.configuration.connections[0].ruleSetIDs = [start.record.id, large.id]
        try store.file.save(store.configuration)
        let bothFull = RuleSetEditorTarget(store: store, kind: .local, previous: start.record)
        XCTAssertThrowsError(try store.confirmRuleSet(update, target: bothFull, enable: false)) {
            XCTAssertEqual($0 as? RuleSetError, .limit)
        }
        XCTAssertEqual(try store.file.load(), bothFull.baseline)
        store.configuration.connections[0].ruleSetIDs = [start.record.id]
        try store.file.save(store.configuration)
        let activeFull = RuleSetEditorTarget(store: store, kind: .local, previous: start.record)
        XCTAssertThrowsError(try store.confirmRuleSet(update, target: activeFull, enable: true)) {
            XCTAssertEqual($0 as? RuleSetError, .limit)
        }
        XCTAssertEqual(try store.file.ruleSetCache.read(start.record), start.data)
        try store.confirmRuleSet(update, target: activeFull, enable: false)
        var saved = try store.file.load()
        XCTAssertEqual(saved.activeConnection.ruleSetIDs, [large.id])
        try saved.select(saved.connections[0].id)
        XCTAssertEqual(try store.file.ruleSetCache.snapshot(for: saved)?.data, update.data)
    }

    func testDraftAndStalePreviewCannotChangeAnActiveConnection() throws {
        let store = try fixture()
        let original = store.configuration
        store.phase = "connected"
        store.beginRoutingDraft()
        let target = RuleSetEditorTarget(store: store, kind: .local)
        let preview = try RuleSetImport(name: "New", source: nil, format: .addresses, input: Data("new.example".utf8))
        try store.confirmRuleSet(preview, target: target, enable: true)
        XCTAssertTrue(store.routingDraft?.changesRules == true)
        XCTAssertEqual(try store.file.load(), original)
        XCTAssertEqual(store.configuration, original)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertNotNil(try store.file.ruleSetCache.snapshot(for: store.routingEditorConfiguration))
        store.discardRoutingDraft()
        XCTAssertThrowsError(try store.file.ruleSetCache.read(preview.record))
        store.beginRoutingDraft()
        XCTAssertThrowsError(try store.confirmRuleSet(preview, target: target, enable: true))
        try store.confirmRuleSet(preview, target: RuleSetEditorTarget(store: store, kind: .local), enable: true)
        store.phase = "idle"
        store.applyRoutingDraft(try XCTUnwrap(store.routingDraft))
        XCTAssertEqual(try store.file.load().enabledRuleSets, [preview.record])
        XCTAssertEqual(try store.file.ruleSetCache.snapshot(for: store.configuration)?.data, preview.data)
    }

    func testFailedRefreshStaleDiskAndMissingSnapshotDoNotBypassRules() async throws {
        let store = try fixture()
        let source = "https://rules.example/rules.txt"
        let preview = try RuleSetImport(name: "Remote", source: source, format: .mihomo, input: Data("+.example.org".utf8))
        try store.confirmRuleSet(preview, target: RuleSetEditorTarget(store: store, kind: .remote), enable: true)
        let current = store.configuration
        let edit = RuleSetEditorTarget(store: store, kind: .remote, previous: preview.record)
        do {
            _ = try await RuleSetSource.prepare(name: "Remote", source: source, format: .mihomo, text: "", previous: preview.record,
                                                cache: store.file.ruleSetCache, runtime: store.file.url.deletingLastPathComponent())
            XCTFail("missing transport accepted")
        } catch { XCTAssertEqual(error as? RuleSetError, .unavailable) }
        XCTAssertEqual(try store.file.load(), current)
        XCTAssertEqual(try store.file.ruleSetCache.read(preview.record), preview.data)
        var other = current
        other.profile.name = "Changed elsewhere"
        try store.file.save(other)
        let candidate = try RuleSetImport(name: "Remote", source: source, format: .mihomo, input: Data("+.example.net".utf8), previous: preview.record)
        XCTAssertThrowsError(try store.confirmRuleSet(candidate, target: edit, enable: false))
        XCTAssertEqual(try store.file.load(), other)
        try store.file.save(current)
        store.file.ruleSetCache.discard([preview.record], keeping: [])
        XCTAssertThrowsError(try store.preflightSwitch(current, company: nil))
        store.localReady = true
        store.connect()
        XCTAssertEqual(store.phase, "failed")
        XCTAssertFalse(store.needsTerminationWait)
        XCTAssertFalse(store.passwordRequested)
        try store.selectRuleSet(preview.record, enabled: false, profile: current.activeProfileID)
        try store.deleteRuleSet(.init(store: store, kind: .remote, previous: preview.record))
        XCTAssertTrue(try store.file.load().ruleSets.isEmpty)
    }

    func testLargeSnapshotHandOffUsesPrivateFileWithoutExpandingSessionOrDependingOnSource() async throws {
        let store = try fixture()
        let root = store.file.url.deletingLastPathComponent()
        let bin = root.appendingPathComponent("bin")
        let helper = bin.appendingPathComponent("GoConnectTransport")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // Inspect the real RouteClient hand-off. The stub cannot talk to a
        // privileged service, create a TUN or alter the computer's network.
        let script = """
        [ "$1" = "service-route" ] || exit 1
        cd "$(dirname "$2")" || exit 2
        [ -f session.json ] && [ -f direct-rules.txt ] || exit 3
        touch received
        while [ -f lease ]; do sleep 0.1; done
        """
        try TransportFixture.install(script, at: helper)
        let source = "https://rules.example/fixture"
        let text = (0..<7000).map { "row\($0).example\n" }.joined()
        let preview = try RuleSetImport(name: "Large", source: source, format: .addresses, input: Data(text.utf8))
        try store.confirmRuleSet(preview, target: .init(store: store, kind: .remote), enable: true)
        let saved = try store.file.load()
        let snapshot = try XCTUnwrap(store.file.ruleSetCache.snapshot(for: saved))
        XCTAssertGreaterThan(snapshot.data.count, RouteSession.maximumBytes)
        let route = RouteClient(temporaryDirectory: root)
        try route.start(port: 23456, token: String(repeating: "t", count: 64), apps: [],
                        gateway: "192.0.2.12", runtime: root, mode: .global,
                        directDomains: saved.directDomains, ruleSet: snapshot)
        defer { route.stop() }
        let dir = URL(fileURLWithPath: try XCTUnwrap(route.companySocketPath)).deletingLastPathComponent()
        let acknowledged = dir.appendingPathComponent("received")
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !FileManager.default.fileExists(atPath: acknowledged.path), route.isRunning, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: acknowledged.path))
        let json = try Data(contentsOf: dir.appendingPathComponent("session.json"))
        XCTAssertLessThanOrEqual(json.count, RouteSession.maximumBytes)
        let session = try JSONDecoder().decode(RouteSession.self, from: json)
        XCTAssertEqual(session.directDomains, saved.directDomains)
        XCTAssertEqual(session.ruleSet, snapshot.manifest)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("rules.example"))
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("row6999"))
        let rules = dir.appendingPathComponent("direct-rules.txt")
        XCTAssertEqual(try Data(contentsOf: rules), preview.data)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: rules.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o700)
        route.stop()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while route.isRunning && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(route.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertEqual(try store.file.ruleSetCache.read(preview.record), preview.data)
    }

    /// Explicit external smoke test. Ordinary verification stays offline.
    func testPublicPresetsThroughUnprivilegedTransport() async throws {
        guard let path = ProcessInfo.processInfo.environment["GOCONNECT_RULESET_SOURCE_RUNTIME"] else {
            throw XCTSkip("requires opt-in public rule download and packaged user runtime")
        }
        let runtime = URL(fileURLWithPath: path)
        let store = try fixture()
        for preset in DomesticRuleSet.allCases {
            let target = RuleSetEditorTarget(store: store, kind: .preset(preset))
            let preview = try await RuleSetSource.prepare(name: preset.name, source: preset.source, format: .mihomo, text: "", previous: nil,
                                                          cache: store.file.ruleSetCache, runtime: runtime)
            print("Verified \(preset.rawValue) domains=\(preview.record.domains) addresses=\(preview.record.addresses) bytes=\(preview.record.bytes) digest=\(preview.record.digest)")
            XCTAssertGreaterThan(preview.record.count, DomainRule.maximumCount)
            XCTAssertEqual(preview.record.preset, preset)
            try store.confirmRuleSet(preview, target: target, enable: true)
        }
        let reloaded = try store.file.load()
        let snapshot = try XCTUnwrap(store.file.ruleSetCache.snapshot(for: reloaded))
        XCTAssertGreaterThan(snapshot.data.count, RouteSession.maximumBytes)
        XCTAssertLessThan(try Data(contentsOf: store.file.url).count, RouteSession.maximumBytes)
        try store.preflightSwitch(reloaded, company: nil)
        let client = TransportClient(runtimeURL: runtime, diagnostics: FaultDiagnostics(directory: store.file.url.deletingLastPathComponent()))
        var started = false
        client.onEvent = { event in if event.event == "ready" { started = true; client.stop() } }
        try client.startProxy(port: 12345, token: String(repeating: "x", count: 64), password: LocalProxyLogin().password,
                              rules: reloaded.directDomains, ruleSet: snapshot)
        let end = ContinuousClock.now.advanced(by: .seconds(22))
        while client.isRunning && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        client.stop()
        client.onEvent = nil
        XCTAssertTrue(started)
        XCTAssertFalse(client.isRunning)
    }
}
