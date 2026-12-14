import GoConnectCore
import XCTest
@testable import GoConnect

@MainActor
final class CompanyLineSelectionTests: XCTestCase {
    private final class Events {
        var starts: [VPNProfile] = []
        var secrets: [String] = []
        var blocked: [UUID] = []
        var stops = 0
    }

    private func fixture() async throws -> (AppStore, Events) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(dataDirectory: root, diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")), refreshRuntime: false, discoverCompanyLocalRoutes: { _ in [] })
        let events = Events()
        store.company = CompanyConnectionStore(actions: .init(start: { profile, password, _, _ in
            events.starts.append(profile); events.secrets.append(password)
        }, prepare: { _, _ in }, block: { events.blocked.append($0) }, stop: { events.stops += 1 },
            canSwitch: { [weak store] in store?.companyLineIsReady($0) == true }), ackTimeoutTicks: 2)

        var config = Configuration()
        config.connections[0].subscription = SubscriptionSelection(subscriptionID: UUID(), nodeName: "Primary")
        for server in ["192.0.2.7", "https://VPN.example.invalid:8443/group", "192.0.2.7:443", "vpn.example.invalid:8443"] {
            var line = SavedConnection()
            line.profile.server = server
            line.profile.username = "fixture-\(config.connections.count)"
            config.connections.append(line)
        }
        store.configuration = config
        var company = CompanyConnectionConfiguration()
        company.enabled = true
        company.primaryProfileID = config.activeProfileID
        company.companyProfileID = config.connections[1].id
        company.networks = ["10.201.0.0/16"]
        company.domains = ["corp.example.invalid"]
        store.companyConfiguration = company
        try store.companyFile.save(company)
        let node = SubscriptionNode(name: "Primary", type: "vless", proxy: ["type": .string("vless")])
        store.companyReservation = try CompanyGatewayResolver.reservation(company, configuration: config, primaryNode: node)
        store.phase = "connected"
        store.connectedAt = Date()
        store.routeSnapshot = try JSONDecoder().decode(RouteSnapshot.self, from: Data("""
        {"state":"ready","updatedAt":1,"vpn":1,"direct":0,"unknown":0,"vpnObserved":true,
         "company":{"state":"blocked","revision":0,"generation":"","proxyPort":1234,"proxyToken":"fixture-default"}}
        """.utf8))
        return (store, events)
    }

    private func route(_ store: AppStore, _ state: String, _ generation: UUID) {
        var company = store.routeSnapshot!.company!
        company.state = state
        company.generation = generation.uuidString
        company.revision += 1
        store.routeSnapshot!.company = company
        store.company.routeState(company)
    }

    private func attach(_ store: AppStore) -> UUID {
        let generation = store.company.generation
        var event = TransportEvent(event: "ready")
        event.companySocket = "/private/tmp/fixture.sock"; event.companyPID = 42; event.companyStartTime = 7
        store.company.handle(event, generation: generation)
        route(store, "active", generation)
        XCTAssertEqual(store.company.phase, "connected")
        return generation
    }

    func testSelectionUsesReservedAuthorityAndAccountWithoutChangingSavedSettingsOrPrimary() async throws {
        let (store, events) = try await fixture()
        let original = store.configuration, start = store.connectedAt
        let saved = try Data(contentsOf: store.companyFile.url)
        let reservation = try XCTUnwrap(store.companyReservation)
        let gateways = try XCTUnwrap(reservation.alternateGateways)
        XCTAssertEqual(gateways.count, 1)
        XCTAssertEqual(gateways[0].host, "vpn.example.invalid")
        XCTAssertEqual(gateways[0].port, 8443)
        let encoded = String(decoding: try JSONEncoder().encode(reservation), as: UTF8.self)
        XCTAssertFalse(encoded.contains("fixture-"))
        XCTAssertFalse(encoded.contains("group"))
        for (i, line) in store.companyLines.enumerated() {
            XCTAssertEqual(try CompanyGatewayResolver.proxyToken(for: line.profile, in: reservation, defaultToken: "default"),
                           i.isMultiple(of: 2) ? "default" : gateways[0].proxyToken)
        }
        let selected = store.companyLines[3]
        store.selectCompanyLine(selected.id)
        XCTAssertEqual(store.selectedCompanyProfileID, selected.id)
        XCTAssertFalse(store.canEditCompanyConnectionSettings)
        XCTAssertThrowsError(try store.disableCompanyConnection())
        store.connectCompany()
        XCTAssertTrue(store.company.passwordRequested)
        store.selectCompanyLine(store.companyLines[0].id)
        store.company.password = "fixture-password"
        store.company.submitPassword()
        XCTAssertEqual(events.starts, [selected.profile])
        _ = attach(store)
        XCTAssertFalse(store.canConnectCompany)
        XCTAssertEqual(store.configuration, original)
        XCTAssertEqual(store.connectedAt, start)
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(try Data(contentsOf: store.companyFile.url), saved)
        XCTAssertEqual(store.companyConfiguration.companyProfileID, store.companyLines[0].id)
    }

    func testCancelKeepsOldLineAndSwitchRequiresBothBlockAndProcessExit() async throws {
        let (store, events) = try await fixture()
        let lines = store.companyLines
        let primary = store.configuration.activeProfileID, start = store.connectedAt
        store.connectCompany(); store.company.password = "old"; store.company.submitPassword()
        let first = attach(store)
        store.selectCompanyLine(lines[1].id)
        store.connectCompany()
        XCTAssertTrue(store.company.requestingSwitch)
        store.company.password = "discard"; store.company.cancelAuthentication()
        XCTAssertEqual(store.company.password, "")
        XCTAssertEqual(store.company.activeProfileID, lines[0].id)
        XCTAssertEqual(store.company.phase, "connected")
        XCTAssertTrue(events.blocked.isEmpty)
        store.connectCompany()
        store.company.password = "new"; store.company.submitPassword()
        XCTAssertEqual(events.blocked, [first])
        XCTAssertEqual(events.stops, 0)
        XCTAssertFalse(store.canSelectCompanyLine)
        store.selectCompanyLine(lines[2].id)
        route(store, "blocked", first)
        XCTAssertEqual(events.stops, 1)
        XCTAssertEqual(events.starts, [lines[0].profile])
        store.company.handle(TransportEvent(event: "stopped"), generation: first)
        XCTAssertEqual(events.starts, [lines[0].profile, lines[1].profile])
        XCTAssertEqual(events.secrets, ["old", "new"])
        let second = attach(store)
        XCTAssertNotEqual(first, second)
        store.company.handle(TransportEvent(event: "error"), generation: first)
        XCTAssertEqual(store.company.activeProfileID, lines[1].id)
        XCTAssertEqual(store.company.phase, "connected")
        XCTAssertEqual(store.configuration.activeProfileID, primary)
        XCTAssertEqual(store.connectedAt, start)
        XCTAssertEqual(store.phase, "connected")
        store.selectCompanyLine(lines[2].id)
        for line in lines.prefix(3) {
            store.beginEditingProfile(line.id)
            XCTAssertFalse(store.canSaveProfileDraft)
            store.closeProfileEditor()
            store.deleteProfile(line.id)
        }
        XCTAssertEqual(store.companyLines, lines)
    }

    func testUnsafeOrStaleSelectionAndMissingReservationAreRejected() async throws {
        let (store, events) = try await fixture()
        let lines = store.companyLines
        store.selectCompanyLine(store.configuration.activeProfileID)
        store.selectCompanyLine(UUID())
        store.configuration.connections[2].profile.server = "unreserved.example.invalid"
        store.selectCompanyLine(lines[1].id)
        XCTAssertEqual(store.selectedCompanyProfileID, lines[0].id)
        for phase in ["testing", "stopping", "connecting", "reconnecting", "protected"] {
            store.phase = phase
            XCTAssertFalse(store.canSelectCompanyLine)
        }
        store.phase = "connected"
        store.companyDraftOpen = true
        XCTAssertFalse(store.canSelectCompanyLine)
        store.companyDraftOpen = false
        store.beginEditingProfile(lines[2].id)
        XCTAssertFalse(store.canSelectCompanyLine)
        store.closeProfileEditor()
        store.updateOperationBlocked = true
        XCTAssertFalse(store.canSelectCompanyLine)
        store.updateOperationBlocked = false
        store.companyConfiguration.networks = ["10.200.0.0/16"]
        XCTAssertFalse(store.canConnectCompany)
        store.companyReservation = nil
        XCTAssertFalse(store.canSelectCompanyLine)
        store.connectCompany()
        XCTAssertFalse(store.company.passwordRequested)
        XCTAssertTrue(events.starts.isEmpty)
    }

    func testLeavingVPNWaitsForRevocationAndTransportExit() async throws {
        let (store, events) = try await fixture()
        store.routeSnapshot?.company?.accessMode = .vpn
        store.connectCompany()
        store.company.password = "fixture"
        store.company.submitPassword()
        let generation = attach(store)
        store.chooseCompanyAccess(.direct)
        XCTAssertEqual(events.blocked, [generation])
        XCTAssertFalse(store.canSelectCompanyLine)
        XCTAssertEqual(store.companyAccessChange?.sent, false)
        XCTAssertEqual(store.companyAccessMode, .vpn)
        route(store, "blocked", generation)
        store.advanceCompanyAccess()
        XCTAssertEqual(events.stops, 1)
        XCTAssertEqual(store.companyAccessChange?.sent, false)
        store.company.handle(TransportEvent(event: "stopped"), generation: generation)
        store.advanceCompanyAccess()
        // This fixture has no service. A missing acknowledgement cannot
        // silently display the requested mode or relax VPN protection.
        XCTAssertNil(store.companyAccessChange)
        XCTAssertNotNil(store.companyAccessIssue)
        XCTAssertEqual(store.companyAccessMode, .vpn)
        XCTAssertEqual(store.phase, "connected")
    }

    func testOptionalGatewaysNeverCrowdOutExistingRouteRules() async throws {
        let (store, _) = try await fixture()
        var session = RouteSession(ownerPID: 42, controlDirectory: "/private/tmp/fixture", token: "fixture",
                                   socksPort: 1234, appPaths: [], gateway: "192.0.2.8")
        session.company = store.companyReservation
        let initialSize = try JSONEncoder().encode(session).count
        session.appPaths = [String(repeating: "a", count: 65_536 - initialSize)]
        let data = try RouteClient.encodeSession(&session)
        XCTAssertLessThanOrEqual(data.count, 65_536)
        let readback = try JSONDecoder().decode(RouteSession.self, from: data)
        XCTAssertEqual(readback.appPaths, session.appPaths)
        XCTAssertEqual(readback.company?.networks, store.companyConfiguration.networks)
        XCTAssertEqual(readback.company?.gatewayIPs, store.companyReservation?.gatewayIPs)
        XCTAssertNil(readback.company?.alternateGateways)
        XCTAssertEqual(readback.company, session.company)
    }

    func testFailedReplacementKeepsPrimaryAndAllowsAnotherCompanyAttempt() async throws {
        let (store, events) = try await fixture()
        let start = store.connectedAt
        store.connectCompany(); store.company.password = "old"; store.company.submitPassword()
        let first = attach(store)
        store.selectCompanyLine(store.companyLines[1].id)
        store.connectCompany(); store.company.password = "new"; store.company.submitPassword()
        store.company.handle(TransportEvent(event: "stopped"), generation: first)
        XCTAssertEqual(events.starts.count, 1)
        route(store, "blocked", first)
        XCTAssertEqual(events.starts.count, 2)
        let second = store.company.generation
        store.company.handle(TransportEvent(event: "error", message: "fixture"), generation: second)
        store.company.handle(TransportEvent(event: "stopped"), generation: second)
        XCTAssertEqual(store.company.phase, "failed")
        XCTAssertEqual(store.routeSnapshot?.company?.state, "blocked")
        XCTAssertEqual(store.phase, "connected")
        XCTAssertEqual(store.connectedAt, start)
        store.selectCompanyLine(store.companyLines[0].id)
        store.connectCompany()
        XCTAssertTrue(store.company.passwordRequested)
        XCTAssertTrue(store.company.password.isEmpty)
    }

    func testInterruptedSwitchNeverRestartsAfterShutdownUpdateOrQuarantine() async throws {
        for interruption in ["primary", "update", "timeout", "before-submit"] {
            let (store, events) = try await fixture()
            store.connectCompany(); store.company.password = "old"; store.company.submitPassword()
            let generation = attach(store)
            store.selectCompanyLine(store.companyLines[1].id)
            store.connectCompany(); store.company.password = "new"
            if interruption == "before-submit" { store.updateOperationBlocked = true }
            store.company.submitPassword()
            if interruption == "before-submit" {
                XCTAssertTrue(events.blocked.isEmpty)
                XCTAssertEqual(store.company.phase, "connected")
                continue
            }
            switch interruption {
            case "primary":
                store.disconnect()
                XCTAssertNil(store.sessionCompanyProfileID)
            case "update": store.updateOperationBlocked = true
            default:
                store.company.tickTimeout(); store.company.tickTimeout()
                XCTAssertEqual(store.company.phase, "quarantined")
            }
            store.company.handle(TransportEvent(event: "stopped"), generation: generation)
            route(store, "blocked", generation)
            XCTAssertEqual(events.secrets, ["old"], interruption)
            XCTAssertFalse(store.company.passwordRequested)
            XCTAssertEqual(store.company.password, "")
        }
    }
}
