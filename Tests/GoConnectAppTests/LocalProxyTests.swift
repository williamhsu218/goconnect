import AppKit
import XCTest
import GoConnectCore
@testable import GoConnect

@MainActor
final class LocalProxyTests: XCTestCase {
    private func fixture(front: String = #"echo '{"event":"ready","port":31998}'"#,
                         backend: String = #"echo '{"event":"ready","port":31997,"addresses":[]}'"#) throws -> (AppStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GoConnect-Local-\(UUID())")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let helper = bin.appendingPathComponent("GoConnectTransport")
        // Never touch the installed service, a public server or a real user profile.
        let program = """
        root=\(ShellQuote.argument(root.path))
        echo "$1" >> "$root/commands"
        IFS= read -r request || exit 1
        case "$1" in
        subscription-session)
            case "$request" in *'"localProxyOnly":true'*) ;; *) exit 2 ;; esac
            \(backend)
            ;;
        proxy-front)
            case "$request" in *'"password"'*) ;; *) exit 2 ;; esac
            case "$request" in *direct.example*) ;; *) exit 2 ;; esac
            \(front)
            ;;
        *) exit 2 ;;
        esac
        cat >/dev/null
        """
        try TransportFixture.install(program, at: helper)
        let diagnostics = FaultDiagnostics(directory: root.appendingPathComponent("log"))
        let service = NetworkServiceClient(statusReader: { _ in
            XCTFail("unexpected privileged service probe")
            return .init(state: "notInstalled")
        })
        let store = AppStore(dataDirectory: root, diagnostics: diagnostics, refreshRuntime: false,
                             transportClient: TransportClient(runtimeURL: root, diagnostics: diagnostics),
                             routeClient: RouteClient(temporaryDirectory: root), networkServiceClient: service)
        addTeardownBlock { @MainActor in
            store.disconnect()
            try await self.wait { !store.needsTerminationWait }
            try? FileManager.default.removeItem(at: root)
        }
        let primary = SubscriptionNode(name: "one", type: "hysteria2", proxy: [:])
        let source = Subscription(payload: .init(name: "fixture", url: "local://fixture", nodes: [primary], updated: 1, userInfo: ""))
        store.subscriptions = [source]
        store.configuration.connections[0].subscription = .init(subscriptionID: source.id, nodeName: primary.name)
        store.configuration.directDomains = [try DomainRule("direct.example")]
        store.configuration.applications = [.init(name: "Gone", bundleID: "fixture.gone", path: "/Applications/Missing-App-For-Proxy-Test.app")]
        try store.file.save(store.configuration)
        store.localReady = true
        store.setLocalProxyOnly(true)
        return (store, root)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(6))
        while !predicate() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(predicate())
    }

    func testLocalProxyExposesOnlyTheFrontAndNeverStartsServiceOrPublicProbe() async throws {
        let (store, root) = try fixture()
        XCTAssertTrue(try store.file.load().activeConnection.localProxyOnly)
        XCTAssertEqual(store.menuBarControlPolicy.actionTitle, "开启本机代理")
        store.setConnectionEnabled(true)
        try await wait { store.phase == "connected" }
        XCTAssertEqual(store.localProxyPort, 31998)
        XCTAssertNil(store.routeSnapshot)
        XCTAssertNil(store.companyReservation)
        XCTAssertFalse(store.canBeginRoutingDraft || store.canConfigureBackup || store.canChangeProxyMode)
        XCTAssertTrue(store.busy && store.needsTerminationWait)
        XCTAssertNotNil(store.updateSafetyState.blockingReason)
        XCTAssertEqual(store.menuBarControlPolicy.actionTitle, "关闭本机代理")
        store.setLocalProxyOnly(false)
        XCTAssertTrue(store.localProxyOnly)
        store.setConnectionEnabled(false, source: .mainWindow)
        XCTAssertNil(store.localProxyPort)
        try await wait { store.phase == "idle" && !store.needsTerminationWait }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("commands"), encoding: .utf8),
                       "subscription-session\nproxy-front\n")
        XCTAssertNil(store.updateSafetyState.blockingReason)
        XCTAssertFalse(String(decoding: try Data(contentsOf: store.file.url), as: UTF8.self).contains("31998"))
        store.setLocalProxyOnly(false)
        XCTAssertFalse(try store.file.load().activeConnection.localProxyOnly)
        XCTAssertEqual(store.configuration.applications.count, 1)
    }

    func testLocalCompanyScopeIsBoundToItsPrimaryAndNeverStartsASecondVPN() async throws {
        let (store, root) = try fixture(front: """
            case "$request" in *company*office.example*|*office.example*company*) ;; *) exit 4 ;; esac
            case "$request" in *"gatewayHost"*|*"account"*|*"dnsServers"*) exit 5 ;; esac
            echo '{"event":"ready","port":31998}'
            """)
        var company = CompanyConnectionConfiguration()
        company.primaryProfileID = store.configuration.activeProfileID
        company.networks = ["10.201.0.0/16"]
        company.domains = ["office.example"]
        XCTAssertNil(try LocalProxyCompanyScope(company: company, configuration: store.configuration))
        company.accessMode = .direct
        XCTAssertEqual(try LocalProxyCompanyScope(company: company, configuration: store.configuration)?.mode, .direct)
        company.accessMode = .vpn
        var other = store.configuration
        try other.add(name: "Another", copyCurrent: true)
        XCTAssertNil(try LocalProxyCompanyScope(company: company, configuration: other))
        store.companyConfiguration = company
        store.connect()
        try await wait { store.phase == "connected" }
        XCTAssertNil(store.companyReservation)
        XCTAssertFalse(store.company.isRunning)
        store.disconnect()
        try await wait { store.phase == "idle" }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("commands"), encoding: .utf8),
                       "subscription-session\nproxy-front\n")
        store.companyConfiguration.domains = ["bad,domain.example"]
        store.connect()
        XCTAssertEqual(store.phase, "failed")
        XCTAssertFalse(store.needsTerminationWait)
    }

    func testFrontFailureAndInterruptedStartupCloseBothProcesses() async throws {
        for front in [#"echo '{"event":"error"}'; exit 1"#, "exit 0", #"echo '{"event":"ready","port":31997}'"#] {
            let (store, _) = try fixture(front: front)
            store.connect()
            try await wait { store.phase == "failed" }
            XCTAssertFalse(store.needsTerminationWait)
            XCTAssertNil(store.localProxyPort)
        }
        for backend in [#"echo '{"event":"ready"}'"#, #"echo '{"event":"ready","port":0}'"#] {
            let (store, root) = try fixture(backend: backend)
            store.connect()
            try await wait { store.phase == "failed" }
            XCTAssertFalse(store.needsTerminationWait)
            XCTAssertNil(store.localProxyPort)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("commands"), encoding: .utf8),
                           "subscription-session\n")
        }
        let (store, _) = try fixture(front: "sleep 0.3")
        store.connect()
        try await wait { store.connectedAt != nil }
        store.disconnect()
        try await wait { store.phase == "idle" }
        XCTAssertFalse(store.needsTerminationWait)
        XCTAssertNil(store.localProxyPort)
    }

    func testSessionCredentialClearingDoesNotEraseNewerClipboardData() throws {
        let a = LocalProxyLogin(), b = LocalProxyLogin()
        XCTAssertNotEqual(a.password, b.password)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(a.copy(to: board))
        XCTAssertEqual(board.string(forType: .string), a.password)
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        a.clearCopy()
        XCTAssertNil(board.string(forType: .string))
        XCTAssertTrue(b.copy(to: board))
        board.clearContents()
        board.setString("next-copy", forType: .string)
        b.clearCopy()
        XCTAssertEqual(board.string(forType: .string), "next-copy")
    }
}
