import Foundation
import GoConnectCore
import XCTest
@testable import GoConnect

@MainActor
final class CompanyAccessTests: XCTestCase {
    private func fixture(_ mode: CompanyAccessMode, route: RouteClient? = nil, addresses: [(String, String)] = []) throws -> AppStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(dataDirectory: root, diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")),
                             refreshRuntime: false, routeClient: route,
                             discoverCompanyLocalRoutes: { CompanyLocalRoutes.candidates($0, addresses: addresses) })
        store.configuration.connections[0].subscription = SubscriptionSelection(subscriptionID: UUID(), nodeName: "example")
        var vpn = SavedConnection()
        vpn.profile.server = "https://vpn.example.invalid"
        vpn.profile.username = "fixture-user"
        store.configuration.connections.append(vpn)
        var config = CompanyConnectionConfiguration()
        config.accessMode = mode
        config.primaryProfileID = store.configuration.activeProfileID
        config.companyProfileID = vpn.id
        config.networks = ["10.207.83.11/32"]
        config.domains = ["corp.example.invalid"]
        store.companyConfiguration = config
        try store.companyFile.save(config)
        return store
    }

    func testLegacyDefaultAndDirectWithoutAnAnyConnectProfile() throws {
        let store = try fixture(.vpn)
        let old = try JSONEncoder().encode(store.companyConfiguration)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("directAccess"))
        XCTAssertEqual(try JSONDecoder().decode(CompanyConnectionConfiguration.self, from: old).accessMode, .vpn)
        store.companyConfiguration.companyProfileID = nil
        store.chooseCompanyAccess(.direct)
        var saved = try store.companyFile.load()
        XCTAssertEqual(saved.accessMode, .direct)
        XCTAssertFalse(saved.enabled)
        XCTAssertNil(saved.companyProfileID)
        let node = SubscriptionNode(name: "primary", type: "vless", proxy: ["type": .string("vless")])
        let reservation = try CompanyGatewayResolver.reservation(saved, configuration: store.configuration, primaryNode: node)
        XCTAssertTrue(reservation.gatewayHost.isEmpty)
        XCTAssertTrue(reservation.gatewayIPs.isEmpty)
        XCTAssertEqual(reservation.accessMode, .direct)
        store.chooseCompanyAccess(.vpn)
        XCTAssertNotNil(store.companyAccessIssue)
        XCTAssertEqual(store.companyAccessMode, .direct)
        store.chooseCompanyAccess(.off)
        saved = try store.companyFile.load()
        XCTAssertEqual(saved.accessMode, .off)
        XCTAssertEqual(saved.networks, reservation.networks)
        XCTAssertEqual(saved.domains, reservation.domains)
    }

    func testOnlyFullyCoveredUnambiguousAddressesCanBeConfirmed() throws {
        let networks = ["10.207.83.0/24", "192.168.31.95/32", "192.168.28.0/22"]
        let address = ("en7", "192.168.30.200/23")
        let candidates = CompanyLocalRoutes.candidates(networks, addresses: [address])
        XCTAssertEqual(candidates, [.init(network: networks[1], interface: address.0, address: address.1)])
        XCTAssertTrue(CompanyLocalRoutes.candidates(networks, addresses: [address, ("en2", "192.168.31.11/24")]).isEmpty)
        let store = try fixture(.direct)
        store.chooseCompanyAccess(.vpn, approvals: candidates)
        XCTAssertEqual(store.companyAccessMode, .direct)
        XCTAssertNotNil(store.companyAccessIssue)
        XCTAssertTrue(store.companyLocalApproval.isEmpty)
        let data = try String(contentsOf: store.companyFile.url, encoding: .utf8)
        XCTAssertFalse(data.contains(address.1))
        XCTAssertFalse(data.contains("localApprovals"))
    }

    func testLocalApprovalIsNotInSavedDefaultOrReusedAfterRelaunch() throws {
        let addresses = [("en7", "192.168.30.12/23")]
        let store = try fixture(.direct, addresses: addresses)
        store.companyConfiguration.networks.append("192.168.31.95/32")
        let candidates = store.companyLocalCandidates
        XCTAssertEqual(candidates.count, 1)
        store.chooseCompanyAccess(.vpn)
        XCTAssertEqual(store.companyAccessMode, .direct)
        store.chooseCompanyAccess(.vpn, approvals: candidates)
        XCTAssertEqual(store.companyAccessMode, .vpn)
        XCTAssertEqual(store.companyLocalApproval, candidates)
        let reloaded = AppStore(dataDirectory: store.companyFile.url.deletingLastPathComponent(), refreshRuntime: false,
                                discoverCompanyLocalRoutes: { CompanyLocalRoutes.candidates($0, addresses: addresses) })
        XCTAssertEqual(reloaded.companyConfiguration, store.companyConfiguration)
        XCTAssertTrue(reloaded.companyLocalApproval.isEmpty)
        XCTAssertFalse(try String(contentsOf: store.companyFile.url, encoding: .utf8).contains("192.168.30.12"))
        store.chooseCompanyAccess(.off)
        XCTAssertTrue(store.companyLocalApproval.isEmpty)
    }

    func testAccessCommandWaitsForServiceAndPreservesPrimaryAndSavedDefault() async throws {
        let route = RouteClient()
        let store = try fixture(.off, route: route)
        let root = store.companyFile.url.deletingLastPathComponent()
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let stub = bin.appendingPathComponent("GoConnectTransport")
        try "#!/bin/sh\nexec /bin/sleep 25\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let node = SubscriptionNode(name: "primary", type: "hysteria2", proxy: ["type": .string("hysteria2")])
        let reservation = try CompanyGatewayResolver.reservation(store.companyConfiguration, configuration: store.configuration, primaryNode: node)
        store.companyReservation = try route.start(port: 1080, token: "fixture", apps: [], gateway: "192.0.2.53",
                                                   runtime: root, mode: .global, company: reservation)
        let dir = URL(fileURLWithPath: try XCTUnwrap(route.companySocketPath)).deletingLastPathComponent()
        let status = dir.appendingPathComponent("status")
        let command = dir.appendingPathComponent("company-command.json")
        func publish(_ mode: String, revision: Int, request: String = "", error: String = "", state: String = "ready") throws {
            var company: [String: Any] = ["state": mode == "vpn" ? "blocked" : mode, "revision": revision,
                                         "generation": "", "accessMode": mode, "accessRequest": request,
                                         "proxyToken": "fixture", "proxyPort": 9876]
            if !error.isEmpty { company["accessError"] = error }
            let snapshot: [String: Any] = ["state": state, "updatedAt": 1, "vpn": 1, "direct": 0,
                                           "unknown": 0, "vpnObserved": true, "company": company]
            try JSONSerialization.data(withJSONObject: snapshot).write(to: status, options: .atomic)
        }
        defer { route.onState = nil; try? publish("off", revision: 5, state: "stopped"); route.stop() }
        func waitFor(_ predicate: () -> Bool) async throws {
            for _ in 0..<160 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Isolated route state timed out")
        }
        let started = Date()
        store.phase = "connected"
        store.connectedAt = started
        let before = try Data(contentsOf: store.companyFile.url)
        try publish("off", revision: 0)
        try await waitFor { store.canChooseCompanyAccess }
        for (index, mode) in [CompanyAccessMode.direct, .vpn, .off, .direct].enumerated() {
            let previous = store.companyAccessMode
            store.chooseCompanyAccess(mode)
            let request = try XCTUnwrap(store.companyAccessChange, "Switch to \(mode) from \(previous) failed \(store.companyAccessIssue ?? "-")")
            XCTAssertTrue(request.sent)
            XCTAssertFalse(store.canChooseCompanyAccess)
            XCTAssertEqual(store.companyAccessMode, previous)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: command)) as? [String: Any])
            XCTAssertEqual(fields["action"] as? String, "access")
            XCTAssertEqual(fields["expectedRevision"] as? Int, index)
            XCTAssertEqual(fields["generation"] as? String, request.id.uuidString)
            XCTAssertEqual(fields["accessMode"] as? String, mode.rawValue)
            XCTAssertNil(fields["networks"])
            if index == 3 {
                try publish("off", revision: index + 1, request: request.id.uuidString, error: "切换失败")
            } else {
                try publish(mode.rawValue, revision: index + 1, request: request.id.uuidString)
            }
            try await waitFor { store.companyAccessChange == nil }
            XCTAssertEqual(store.companyAccessMode, index == 3 ? previous : mode)
            XCTAssertEqual(store.hasCompanySession, index == 1)
            XCTAssertEqual(store.companyReservation?.accessMode, store.companyAccessMode)
            XCTAssertEqual(store.phase, "connected")
            XCTAssertEqual(store.connectedAt, started)
            XCTAssertEqual(try Data(contentsOf: store.companyFile.url), before)
        }
        XCTAssertEqual(store.companyAccessIssue, "切换失败")
    }
}
