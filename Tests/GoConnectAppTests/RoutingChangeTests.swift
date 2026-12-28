import Foundation
import SwiftUI
import XCTest
import GoConnectCore
@testable import GoConnect

@MainActor
final class RoutingChangeTests: XCTestCase {
    private let primary = SubscriptionNode(name: "primary", type: "hysteria2", proxy: ["type": .string("hysteria2")])
    private let backup = SubscriptionNode(name: "backup", type: "vless", proxy: ["type": .string("vless"), "password": .string("synthetic-only")])

    private struct Fixture {
        let root: URL
        let store: AppStore
        let route: RouteClient
        let transport: TransportClient
        let source: Subscription
        func starts() -> String {
            (try? String(contentsOf: root.appendingPathComponent("starts"), encoding: .utf8)) ?? ""
        }
        func enable(_ name: String) throws {
            try Data().write(to: root.appendingPathComponent(name))
        }
    }

    private func snapshot(_ state: String = "reachable", issue: String = "", time: Int64? = nil) throws -> RouteSnapshot {
        let via = state == "reachable" ? "ok" : "timeout"
        let data = """
        {"state":"ready","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":true,
         "pathHealth":{"state":"\(state)","issue":"\(issue)","sampledAt":\(time ?? AppStore.nowMilliseconds),
          "proxyHTTPS":{"result":"\(via)","durationMs":10},"proxyDoH":{"result":"\(via)","durationMs":10},
          "directHTTPS":{"result":"ok","durationMs":10}}}
        """
        return try JSONDecoder().decode(RouteSnapshot.self, from: Data(data.utf8))
    }

    /// Only synthetic nodes and a private fixture binary are used. Never invoke
    /// an installed helper, keychain, route command or network probe.
    private func fixture(probe: (@MainActor (SubscriptionNode) async -> NodeLatencyResult)? = nil) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GoConnect-switch-\(UUID())")
        let bin = root.appendingPathComponent("runtime/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let healthy = String(decoding: try JSONEncoder().encode(snapshot()), as: UTF8.self)
        let failed = String(decoding: try JSONEncoder().encode(snapshot("degraded", issue: "proxy_path")), as: UTF8.self)
        let helper = bin.appendingPathComponent("GoConnectTransport")
        let script = """
        root=\(ShellQuote.argument(root.path))
        case "$1" in
        public-ip) cat >/dev/null; echo '{"event":"public_ip"}'; exit 0 ;;
        subscription-session|session)
            IFS= read -r request || exit 1
            case "$request" in
            *target.example.invalid*)
                case "$request" in
                *'"password":"target-only"'*) printf B >> "$root/starts"; node=B ;;
                *) printf X >> "$root/starts"; exit 2 ;;
                esac ;;
            *original.example.invalid*)
                case "$request" in
                *'"password":"original-only"'*) printf A >> "$root/starts"; node=A ;;
                *) printf X >> "$root/starts"; exit 2 ;;
                esac ;;
            *'"name":"backup"'*) printf B >> "$root/starts"; node=B ;;
            *) printf A >> "$root/starts"; node=A ;;
            esac
            printf %s "$node" > "$root/node"
            if test -e "$root/reject-all" || { test "$node" = B && test -e "$root/reject"; }; then
                echo '{"event":"error","message":"fixture refused"}'
                exit 0
            fi
            echo '{"event":"ready","port":12345,"gateway":"192.0.2.1","addresses":[]}'
            while IFS= read -r command; do
                if test "$command" = renew-upstream; then
                    printf R >> "$root/renewals"
                    if test -e "$root/reject-renewal"; then
                        echo '{"event":"upstream_reloaded","passed":false}'
                    else
                        echo '{"event":"upstream_reloaded","passed":true}'
                    fi
                fi
            done
            ;;
        service-route)
            dir=$(dirname "$2")
            cp "$2" "$root/last-session"
            if test "$(cat "$root/node")" = B && test -e "$root/degraded"; then
                echo '\(failed)' > "$dir/status"
            else
                echo '\(healthy)' > "$dir/status"
            fi
            i=0
            while test -e "$dir/lease" && test "$i" -lt 600; do i=$((i+1)); sleep 0.05; done
            if test -e "$root/unclean"; then
                echo '{"state":"failed","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":true}' > "$dir/status"
            else
                echo '{"state":"stopped","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":true}' > "$dir/status"
            fi
            ;;
        *) exit 2 ;;
        esac
        """
        try TransportFixture.install(script, at: helper)
        let diagnostics = FaultDiagnostics(directory: root.appendingPathComponent("logs"))
        let transport = TransportClient(runtimeURL: root.appendingPathComponent("runtime"), diagnostics: diagnostics)
        let route = RouteClient(temporaryDirectory: root)
        let service = NetworkServiceClient(statusReader: { _ in .init(state: "ready", cleanIdle: true) })
        let testProbe: @MainActor (SubscriptionNode) async -> NodeLatencyResult = { _ in
            var value = NodeLatencyResult(outcome: .success, milliseconds: 25)
            value.physicalInterface = "fixture"
            return value
        }
        let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: diagnostics,
                             refreshRuntime: false, transportClient: transport, routeClient: route,
                             networkServiceClient: service, measureBackup: probe ?? testProbe,
                             discoverCompanyLocalRoutes: { _ in [] })
        addTeardownBlock { @MainActor in
            store.disconnect()
            let limit = ContinuousClock.now.advanced(by: .seconds(4))
            while (transport.isRunning || route.isRunning) && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertFalse(transport.isRunning || route.isRunning)
            try? FileManager.default.removeItem(at: root)
        }
        let source = Subscription(payload: SubscriptionPayload(name: "fixture", url: "local://fixture",
                                                               nodes: [primary, backup], updated: 1, userInfo: ""))
        store.subscriptions = [source]
        try store.subscriptionFile.save([source])
        store.configuration.routingMode = .global
        store.configuration.connections[0].subscription = .init(subscriptionID: source.id, nodeName: primary.name)
        try store.file.save(store.configuration)
        store.localReady = true
        store.phase = "connected"
        store.sessionSubscriptionNode = primary
        route.onSnapshot?(try snapshot())
        return Fixture(root: root, store: store, route: route, transport: transport, source: source)
    }

    private func wait(for predicate: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(12))
        while !predicate() && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(predicate(), "The isolated switch did not reach its expected state")
    }

    private func outage(_ id: UInt64) throws -> RouteSnapshot {
        var value = try snapshot("degraded", issue: "proxy_path")
        value.pathHealth?.startedAt = AppStore.nowMilliseconds - 1_000
        value.pathHealth?.sampleID = id
        value.pathHealth?.consecutiveFailures = Int(id)
        return value
    }

    private func renderIfRequested(_ view: some View, name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["GOCONNECT_TEST_RENDER_DIR"] else { return }
        let host = NSHostingView(rootView: view.frame(width: 900, height: 680).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    func testNodeRenewalKeepsLeaseAndWaitsForFreshVerification() async throws {
        let f = try fixture(), store = f.store
        store.phase = "connecting"
        try f.transport.start(node: primary, token: "fixture")
        try await wait { store.phase == "connected" && f.route.isRunning }
        let data = try Data(contentsOf: f.root.appendingPathComponent("last-session"))
        let session = try JSONDecoder().decode(RouteSession.self, from: data)
        XCTAssertEqual(session.nodeProtocol, primary.type)
        let lease = URL(fileURLWithPath: session.controlDirectory).appendingPathComponent("lease")
        let original = try Data(contentsOf: lease)
        f.route.onSnapshot?(try outage(2))
        XCTAssertFalse(store.nodeRecovery.pending)
        store.beginRoutingDraft()
        f.route.onSnapshot?(try outage(3))
        XCTAssertFalse(store.nodeRecovery.pending)
        store.routingDraft = nil
        f.route.onSnapshot?(try outage(4))
        try await wait { if case .verifying = store.nodeRecovery.phase { return true }; return false }
        XCTAssertFalse(store.canConfigureBackup || store.canTestNodes)
        try renderIfRequested(DiagnosticsView(store: store), name: "node-renewal")
        var healthy = try snapshot()
        healthy.pathHealth?.sampleID = 5
        healthy.pathHealth?.startedAt = AppStore.nowMilliseconds - 30_000
        f.route.onSnapshot?(healthy)
        XCTAssertTrue(store.nodeRecovery.pending)
        try await Task.sleep(for: .milliseconds(10))
        healthy = try snapshot()
        healthy.pathHealth?.sampleID = 6
        healthy.pathHealth?.startedAt = AppStore.nowMilliseconds - 1
        f.route.onSnapshot?(healthy)
        XCTAssertFalse(store.nodeRecovery.pending)
        XCTAssertTrue(f.transport.isRunning && f.route.isRunning)
        XCTAssertEqual(try Data(contentsOf: lease), original)
        XCTAssertEqual(try String(contentsOf: f.root.appendingPathComponent("renewals"), encoding: .utf8), "R")
        XCTAssertEqual(f.starts(), "A")
        XCTAssertEqual(store.phase, "connected")
        try renderIfRequested(SubscriptionsView(store: store), name: "node-latency")
    }

    func testFailedBackupCanRenewPrimaryButCannotLoopOrRevokeLease() async throws {
        let f = try fixture(probe: { _ in .init(outcome: .timeout) }), store = f.store
        try store.setBackup(backup, for: store.configuration.activeProfileID)
        try f.enable("reject-renewal")
        store.phase = "connecting"
        try f.transport.start(node: primary, token: "fixture")
        try await wait { store.phase == "connected" && f.route.isRunning }
        f.route.onSnapshot?(try outage(3))
        XCTAssertTrue(store.checkingBackup)
        XCTAssertFalse(store.nodeRecovery.pending)
        try await wait { store.nodeRecovery.attempts == 1 && !store.nodeRecovery.pending }
        f.route.onSnapshot?(try outage(4))
        XCTAssertEqual(store.nodeRecovery.attempts, 1)
        XCTAssertFalse(store.switchInProgress)
        XCTAssertTrue(f.transport.isRunning && f.route.isRunning)
        XCTAssertEqual(f.starts(), "A")
    }

    func testDraftOnlyChangesTheEditorAndCanBeDiscardedOrSavedOffline() throws {
        let f = try fixture(), store = f.store
        let app = AllowedApplication(name: "sample", bundleID: "", path: "/usr/bin/curl")
        let original = store.configuration
        XCTAssertFalse(store.canWriteRouting)
        store.beginRoutingDraft()
        XCTAssertTrue(store.canWriteRouting)
        store.toggle(app, excluded: true)
        store.updateDirectAppDNS(true)
        store.updateRoutingMode(.whitelist)
        store.toggle(app)
        try store.saveDirectRules([DomainRule("example.org")], for: original.activeProfileID)
        XCTAssertEqual(store.routingEditorConfiguration.applications, [app])
        XCTAssertEqual(store.routingEditorConfiguration.excludedApplications, [app])
        XCTAssertTrue(store.routingEditorConfiguration.activeConnection.directAppDNS)
        XCTAssertFalse(store.routingEditorConfiguration.activeConnection.usesDirectAppDNS)
        XCTAssertTrue(store.updateSafetyState.hasUnsavedDraft)
        XCTAssertEqual(store.configuration, original)
        XCTAssertEqual(try store.file.load(), original)
        XCTAssertEqual(store.phase, "connected")
        store.discardRoutingDraft()
        XCTAssertEqual(store.routingEditorConfiguration, original)
        store.beginRoutingDraft()
        try store.saveDirectRules([DomainRule("example.net")], for: original.activeProfileID)
        let draft = try XCTUnwrap(store.routingDraft)
        store.disconnect()
        store.connect()
        XCTAssertEqual(store.phase, "idle")
        store.applyRoutingDraft(draft)
        XCTAssertNil(store.routingDraft)
        XCTAssertEqual(try store.file.load(), draft.proposed)
        XCTAssertEqual(store.phase, "idle")
        XCTAssertEqual(f.starts(), "")
    }

    func testStaleSelectionStaleDiskAndCompanyOverlapAllBlockBeforeDisconnect() throws {
        let f = try fixture(), store = f.store, original = f.store.configuration
        store.useNode(backup, in: f.source)
        let draft = try XCTUnwrap(store.routingDraft)
        XCTAssertTrue(store.reviewingRoutingDraft)
        store.subscriptions[0].payload.nodes[1].proxy["credential"] = .string("changed")
        store.applyRoutingDraft(draft)
        XCTAssertTrue(store.isError)
        store.subscriptions = [f.source]
        var changed = f.source
        changed.payload.nodes[1].proxy["password"] = .string("new")
        try store.subscriptionFile.save([changed])
        store.applyRoutingDraft(draft)
        XCTAssertTrue(store.isError)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertFalse(store.switchInProgress)
        XCTAssertEqual(try store.subscriptionFile.load(), [changed])
        try store.subscriptionFile.save([f.source])
        var other = original
        other.profile.name = "external change"
        try store.file.save(other)
        store.applyRoutingDraft(draft)
        XCTAssertEqual(try store.file.load(), other)
        try store.file.save(original)
        store.companyLocalApproval = [.init(network: "10.0.0.0/8", interface: "en0", address: "10.0.0.2")]
        store.applyRoutingDraft(draft)
        XCTAssertFalse(store.networkRecoveryActive)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(store.configuration, original)
        XCTAssertEqual(store.sessionSubscriptionNode, primary)
        XCTAssertEqual(store.routingDraft, draft)
        XCTAssertEqual(f.starts(), "")
    }

    func testManualChangeWaitsForNewRouteBeforeCommitting() async throws {
        let f = try fixture(), store = f.store, original = f.store.configuration
        // The old session has real child-process ownership and a lease.
        store.phase = "connecting"
        try f.transport.start(node: primary, token: "fixture")
        try await wait { store.phase == "connected" && f.route.isRunning }
        store.beginRoutingDraft()
        store.updateDirectAppDNS(true)
        store.toggle(AllowedApplication(name: "curl", bundleID: "", path: "/usr/bin/curl"), excluded: true)
        try store.saveDirectRules([DomainRule("example.com")], for: original.activeProfileID)
        store.useNode(backup, in: f.source)
        let draft = try XCTUnwrap(store.routingDraft)
        store.applyRoutingDraft(draft)
        XCTAssertTrue(store.switchInProgress)
        XCTAssertEqual(try store.file.load(), original)
        try await wait { store.phase == "authorizing" && store.sessionSubscriptionNode == self.backup }
        XCTAssertEqual(try store.file.load(), original)
        XCTAssertFalse(store.canWriteRouting)
        try await wait { !store.switchInProgress }
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(f.starts(), "AB")
        XCTAssertNil(store.routingDraft)
        XCTAssertEqual(store.configuration, draft.proposed)
        XCTAssertEqual(try store.file.load(), draft.proposed)
        let session = try JSONDecoder().decode(RouteSession.self, from: Data(contentsOf: f.root.appendingPathComponent("last-session")))
        XCTAssertEqual(session.directAppDNS, true)
        XCTAssertEqual(session.appPaths, ["/usr/bin/curl"])
        XCTAssertEqual(session.directDomains, draft.proposed.directDomains)
    }

    func testSharedRuleUpdateRejectsMissingSnapshotRestoresOldCopyAndCommitsOnlyOnSuccess() async throws {
        let f = try fixture(), store = f.store
        let cache = store.file.ruleSetCache
        store.phase = "idle"
        let old = try RuleSetImport(name: "Shared", source: nil, format: .addresses, input: Data("old.example\n".utf8))
        try store.confirmRuleSet(old, target: .init(store: store, kind: .local), enable: true)
        let original = store.configuration
        store.connect()
        try await wait { store.phase == "connected" && f.route.isRunning }
        let lastSession = f.root.appendingPathComponent("last-session")
        func digest() throws -> String? {
            try JSONDecoder().decode(RouteSession.self, from: Data(contentsOf: lastSession)).ruleSet?.sha256
        }
        XCTAssertEqual(try digest(), old.record.digest)
        store.beginRoutingDraft()
        let new = try RuleSetImport(name: "Shared", source: nil, format: .addresses, input: Data("new.example\n".utf8),
                                    previous: old.record, oldData: old.data)
        try store.confirmRuleSet(new, target: .init(store: store, kind: .local, previous: old.record), enable: true)
        store.useNode(backup, in: f.source)
        let draft = try XCTUnwrap(store.routingDraft)
        for missing in [old, new] {
            cache.discard([missing.record], keeping: [])
            store.applyRoutingDraft(draft)
            XCTAssertFalse(store.switchInProgress)
            XCTAssertTrue(f.route.isRunning && f.transport.isRunning)
            XCTAssertEqual(f.starts(), "A")
            XCTAssertEqual(try store.file.load(), original)
            try cache.store(missing.data, for: missing.record)
        }
        try f.enable("degraded")
        store.applyRoutingDraft(draft)
        try await wait { !store.switchInProgress }
        XCTAssertEqual(f.starts(), "ABA")
        XCTAssertEqual(try store.file.load(), original)
        XCTAssertEqual(try digest(), old.record.digest)
        XCTAssertEqual(try cache.read(old.record), old.data)
        XCTAssertEqual(try cache.read(new.record), new.data)
        XCTAssertEqual(store.routingDraft, draft)
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("degraded"))
        store.applyRoutingDraft(draft)
        try await wait { !store.switchInProgress }
        XCTAssertEqual(f.starts(), "ABAB")
        XCTAssertNil(store.routingDraft)
        XCTAssertEqual(try store.file.load(), draft.proposed)
        XCTAssertEqual(try digest(), new.record.digest)
        XCTAssertThrowsError(try cache.read(old.record))
        XCTAssertEqual(try cache.read(new.record), new.data)
    }

    func testFullSessionByteLimitIsCheckedBeforeStoppingAnActiveLease() async throws {
        let f = try fixture(), store = f.store
        store.phase = "connecting"
        try f.transport.start(node: primary, token: "fixture")
        try await wait { store.phase == "connected" && f.route.isRunning }
        let label = String(repeating: "a", count: 52)
        let all = try (0..<DomainRule.maximumCount).map {
            try DomainRule(String(format: "h%03d.", $0) + "\(label).\(label).example")
        }
        // The array fits by itself. The full session with the lease path,
        // credentials and service fields is too large.
        let stride = try JSONEncoder().encode([all[0]]).count - 1
        let rules = Array(all.prefix((RouteSession.maximumBytes - 1) / stride))
        XCTAssertEqual(try DomainRule.validated(rules), rules)
        store.beginRoutingDraft()
        try store.saveDirectRules(rules, for: store.configuration.activeProfileID)
        let draft = try XCTUnwrap(store.routingDraft)
        store.applyRoutingDraft(draft)
        XCTAssertTrue(store.isError)
        XCTAssertTrue(store.message?.contains("过大") == true)
        XCTAssertTrue(f.route.isRunning && f.transport.isRunning)
        XCTAssertFalse(store.switchInProgress)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(store.routingDraft, draft)
        XCTAssertEqual(try store.file.load(), draft.original)
        XCTAssertEqual(f.starts(), "A")
    }

    func testSavedGatewaysKeepDistinctOneTimePasswordsDuringSwitchAndRecovery() async throws {
        for reject in [true, false] {
            let f = try fixture(), store = f.store
            store.sessionSubscriptionNode = nil
            store.configuration.connections[0].subscription = nil
            store.configuration.profile.server = "original.example.invalid"
            store.configuration.profile.username = "old"
            var target = SavedConnection(routingMode: .global)
            target.profile.server = "target.example.invalid"
            target.profile.username = "new"
            store.configuration.connections.append(target)
            let before = store.configuration
            try store.file.save(before)
            store.stageSavedLine(target.id)
            let draft = try XCTUnwrap(store.routingDraft)
            XCTAssertTrue(draft.changesNode)
            store.applyRoutingDraft(draft, reconnectPassword: "original-only")
            XCTAssertEqual(store.phase, "connected")
            XCTAssertFalse(store.switchInProgress)
            XCTAssertEqual(f.starts(), "")
            if reject { try f.enable("reject") }
            store.applyRoutingDraft(draft, reconnectPassword: "original-only", targetPassword: "target-only")
            try await wait { !store.switchInProgress }
            XCTAssertEqual(store.phase, "connected")
            XCTAssertEqual(f.starts(), reject ? "BA" : "B")
            XCTAssertEqual(try store.file.load(), reject ? before : draft.proposed)
            XCTAssertEqual(store.routingDraft != nil, reject)
            XCTAssertTrue(store.password.isEmpty)
            XCTAssertFalse(try String(contentsOf: store.file.url, encoding: .utf8).contains("-only"))
            store.disconnect()
        }
    }

    func testCompanyExceptionOrStaleCatalogPreventsAutomaticProbe() throws {
        let f = try fixture(), store = f.store
        try store.setBackup(backup, for: store.configuration.activeProfileID)
        var reservation = CompanyReservation(networks: [], domains: [], dnsServers: [],
                                             gatewayHost: "", gatewayPort: 443, gatewayIPs: [])
        reservation.accessMode = .vpn
        store.companyReservation = reservation
        f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
        XCTAssertFalse(store.checkingBackup)
        store.companyReservation = nil
        try store.subscriptionFile.save([])
        XCTAssertThrowsError(try store.setBackup(backup, for: store.configuration.activeProfileID))
        f.route.onSnapshot?(try snapshot("checking"))
        f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
        XCTAssertFalse(store.checkingBackup)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(f.starts(), "")
    }

    func testFailedNodeAndFailedPathHealthBothRestorePreviousSession() async throws {
        for failure in ["reject", "degraded"] {
            let f = try fixture(), store = f.store
            try f.enable(failure)
            let before = store.configuration
            store.useNode(backup, in: f.source)
            let draft = try XCTUnwrap(store.routingDraft)
            store.applyRoutingDraft(draft)
            try await wait { !store.switchInProgress }
            XCTAssertEqual(store.phase, "connected")
            XCTAssertEqual(store.sessionSubscriptionNode, primary)
            XCTAssertEqual(store.configuration, before)
            XCTAssertEqual(try store.file.load(), before)
            XCTAssertEqual(store.routingDraft, draft)
            XCTAssertTrue(store.isError)
            XCTAssertEqual(f.starts(), "BA")
            store.disconnect()
        }
    }

    func testUnconfirmedCleanupNeverLaunchesANewOwner() async throws {
        let f = try fixture(), store = f.store
        store.phase = "connecting"
        try f.transport.start(node: primary, token: "fixture")
        try await wait { store.phase == "connected" && f.route.isRunning }
        try f.enable("unclean")
        store.useNode(backup, in: f.source)
        store.applyRoutingDraft(try XCTUnwrap(store.routingDraft))
        try await wait { !store.switchInProgress && !f.route.isRunning }
        XCTAssertEqual(f.starts(), "A")
        XCTAssertEqual(try store.file.load(), store.configuration)
        XCTAssertNotEqual(store.phase, "connected")
    }

    func testExplicitStopCancelsSwitchAndBothStartupFailuresStopAfterOneRestore() async throws {
        let f = try fixture(), store = f.store
        store.useNode(backup, in: f.source)
        store.applyRoutingDraft(try XCTUnwrap(store.routingDraft))
        try await wait { store.phase == "authorizing" }
        store.disconnect()
        try await wait { store.phase == "idle" }
        XCTAssertEqual(f.starts(), "B")
        XCTAssertFalse(store.networkRecoveryActive)
        XCTAssertEqual(store.configuration, try store.file.load())
        XCTAssertNotNil(store.routingDraft)
        let second = try fixture()
        try second.enable("reject-all")
        second.store.useNode(backup, in: second.source)
        second.store.applyRoutingDraft(try XCTUnwrap(second.store.routingDraft))
        try await wait { !second.store.switchInProgress }
        XCTAssertEqual(second.starts(), "BA")
        XCTAssertEqual(second.store.phase, "failed")
        XCTAssertEqual(try second.store.file.load(), second.store.configuration)
    }

    func testAutomaticSwitchIsOptInTemporaryAndAllowsExplicitReturnToPrimary() async throws {
        let f = try fixture(), store = f.store
        let broken = try snapshot("degraded", issue: "proxy_path")
        f.route.onSnapshot?(broken)
        XCTAssertFalse(store.checkingBackup)
        try store.setBackup(backup, for: store.configuration.activeProfileID)
        let saved = try store.file.load()
        XCTAssertEqual(store.designatedBackup, backup)
        XCTAssertFalse(try String(contentsOf: store.file.url, encoding: .utf8).contains("synthetic-only"))
        f.route.onSnapshot?(try snapshot("checking", issue: "proxy_path"))
        XCTAssertFalse(store.checkingBackup)
        f.route.onSnapshot?(broken)
        XCTAssertTrue(store.checkingBackup)
        try await wait { !store.checkingBackup && !store.switchInProgress }
        XCTAssertEqual(f.starts(), "B")
        XCTAssertTrue(store.usingBackup)
        XCTAssertEqual(store.configuration, saved)
        XCTAssertEqual(try store.file.load(), saved)
        f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
        XCTAssertFalse(store.checkingBackup)
        store.useNode(primary, in: f.source)
        let draft = try XCTUnwrap(store.routingDraft)
        XCTAssertTrue(draft.returnToPrimary)
        store.applyRoutingDraft(draft)
        try await wait { !store.switchInProgress }
        XCTAssertEqual(f.starts(), "BA")
        XCTAssertFalse(store.usingBackup)
        XCTAssertEqual(try store.file.load(), saved)
    }

    func testAutomaticFailureRestoresOnceAndDoesNotStartAnotherSwitch() async throws {
        let f = try fixture(), store = f.store
        try f.enable("degraded")
        try store.setBackup(backup, for: store.configuration.activeProfileID)
        let original = try store.file.load()
        f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
        try await wait { !store.checkingBackup && !store.switchInProgress }
        XCTAssertEqual(f.starts(), "BA")
        XCTAssertTrue(store.failoverMonitor.attempted)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(store.sessionSubscriptionNode, primary)
        XCTAssertEqual(try store.file.load(), original)
        XCTAssertTrue(store.isError)
        f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
        XCTAssertFalse(store.checkingBackup || store.switchInProgress)
        XCTAssertEqual(f.starts(), "BA")
    }

    func testCatalogChangeDuringHandoffBlocksCommitAndStaleReconnect() async throws {
        let f = try fixture(), store = f.store
        store.useNode(backup, in: f.source)
        let draft = try XCTUnwrap(store.routingDraft)
        store.applyRoutingDraft(draft)
        try await wait { store.phase == "authorizing" }
        try store.subscriptionFile.save([])
        try await wait { !store.switchInProgress && !f.route.isRunning && !f.transport.isRunning }
        XCTAssertEqual(f.starts(), "B")
        XCTAssertEqual(store.routingDraft, draft)
        XCTAssertEqual(try store.file.load(), draft.original)
        XCTAssertEqual(try store.subscriptionFile.load(), [])
        XCTAssertTrue(store.isError)
    }

    func testFailedOrNonIndependentBackupChecksLeavePrimaryAlone() async throws {
        for result in [NodeLatencyResult(outcome: .timeout), NodeLatencyResult(outcome: .success, milliseconds: 30)] {
            let f = try fixture(probe: { _ in result }), store = f.store
            try store.setBackup(backup, for: store.configuration.activeProfileID)
            f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
            XCTAssertTrue(store.checkingBackup)
            try await wait { !store.checkingBackup }
            XCTAssertTrue(store.isError)
            XCTAssertEqual(store.phase, "connected")
            XCTAssertEqual(store.sessionSubscriptionNode, primary)
            XCTAssertEqual(f.starts(), "")
        }
    }

    func testRecoveryOrCatalogChangeDuringCheckCancelsFailover() async throws {
        for mutation in ["healthy", "credentials", "disk", "cancel"] {
            let f = try fixture(), store = f.store
            try store.setBackup(backup, for: store.configuration.activeProfileID)
            f.route.onSnapshot?(try snapshot("degraded", issue: "proxy_path"))
            XCTAssertTrue(store.checkingBackup)
            if mutation == "healthy" { f.route.onSnapshot?(try snapshot()) }
            if mutation == "credentials" {
                store.subscriptions[0].payload.nodes[1].proxy["password"] = .string("new")
                XCTAssertNil(store.designatedBackup)
            }
            if mutation == "disk" { try store.subscriptionFile.save([]) }
            if mutation == "cancel" { store.disconnect() }
            try await wait { !store.checkingBackup }
            XCTAssertFalse(store.networkRecoveryActive)
            XCTAssertEqual(store.phase, mutation == "cancel" ? "idle" : "connected")
            XCTAssertEqual(f.starts(), "")
        }
    }
}
