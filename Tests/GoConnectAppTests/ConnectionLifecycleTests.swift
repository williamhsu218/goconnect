import AppKit
import Foundation
import XCTest
import GoConnectCore
@testable import GoConnect

@MainActor
final class ConnectionLifecycleTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GoConnect-lifecycle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func runtime(in directory: URL, script: String) throws -> URL {
        let runtime = directory.appendingPathComponent("runtime")
        let bin = runtime.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let helper = bin.appendingPathComponent("GoConnectTransport")
        // The independent address probe must not count as another VPN start.
        let probe = "if [ \"$1\" = public-ip ]; then cat >/dev/null; printf '%s\\n' '{\"event\":\"public_ip\"}'; exit 0; fi\n"
        try ("#!/bin/sh\n" + probe + script).write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        return runtime
    }
    // macOS can take seconds to start a newly written executable for the first
    // time. Validate the synthetic script in setup, before measuring lifecycle
    // deadlines. Its public-IP branch cannot start or count a VPN session.
    private func verifyFixtureStartup(_ runtime: URL) throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = runtime.appendingPathComponent("bin/GoConnectTransport")
        process.arguments = ["public-ip"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let data = try XCTUnwrap(try output.fileHandleForReading.readToEnd())
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"event":"public_ip"}"# + "\n")
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Isolated lifecycle did not reach its expected state")
    }

    func testCancelledQueuedConnectCannotStartInsideNewAttempt() async throws {
        let root = try directory(), marker = root.appendingPathComponent("starts")
        let runtime = try runtime(in: root, script: """
        IFS= read -r request
        printf x >> \(ShellQuote.argument(marker.path))
        printf '%s\\n' '{"event":"ready","port":12345,"gateway":"192.0.2.1","addresses":[]}'
        while IFS= read -r ignored; do :; done
        """
        )
        try verifyFixtureStartup(runtime)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let diagnostics = FaultDiagnostics(directory: root.appendingPathComponent("logs"))
        let transport = TransportClient(runtimeURL: runtime, diagnostics: diagnostics)
        let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: diagnostics, refreshRuntime: false, transportClient: transport)
        store.localReady = true
        store.configuration.profile.server = "https://vpn.example.invalid"
        store.configuration.profile.username = "isolated-fixture"
        store.password = "synthetic-password"
        store.connect(test: true)
        store.disconnect()
        store.password = "synthetic-password"
        store.connect(test: true)
        try await waitUntil { store.phase == "testing" }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "x", "The cancelled attempt must never launch a helper")
        XCTAssertTrue(transport.isRunning)
        store.disconnect()
        try await waitUntil { store.phase == "idle" && !transport.isRunning }
        _ = await diagnostics.export()
    }

    func testFailedRouteCleanupDoesNotBecomeSuccessfulDisconnect() throws {
        let root = try directory()
        let runtime = try runtime(in: root, script: "exec /bin/sleep 60\n")
        let controls = root.appendingPathComponent("controls")
        try FileManager.default.createDirectory(at: controls, withIntermediateDirectories: true)
        let route = RouteClient(temporaryDirectory: controls)
        let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")), refreshRuntime: false, routeClient: route)
        try route.start(port: 12345, token: String(repeating: "x", count: 40), apps: [], gateway: "192.0.2.1", runtime: runtime, mode: .whitelist)
        let session = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: controls, includingPropertiesForKeys: nil).first)
        let status = """
        {"state":"failed","message":"合成路由清理失败，请导出诊断。","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}
        """
        try status.write(to: session.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        store.phase = "connected"
        store.disconnect()
        XCTAssertEqual(store.phase, "cleanupPending")
        XCTAssertFalse(store.connectionControlState.canToggle)
        XCTAssertFalse(store.connectionControlState.isWorking)
        XCTAssertTrue(store.isError)
        XCTAssertEqual(store.message, "合成路由清理失败，请导出诊断。")
        XCTAssertFalse(route.isRunning)
        XCTAssertFalse(store.activity.contains { $0.message == "已断开。" })
    }

    func testCleanRouteStopStillCompletesDisconnect() throws {
        let root = try directory()
        let runtime = try runtime(in: root, script: "exec /bin/sleep 60\n")
        let controls = root.appendingPathComponent("controls")
        try FileManager.default.createDirectory(at: controls, withIntermediateDirectories: true)
        let route = RouteClient(temporaryDirectory: controls)
        let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")), refreshRuntime: false, routeClient: route)
        try route.start(port: 12345, token: String(repeating: "x", count: 40), apps: [], gateway: "192.0.2.1", runtime: runtime, mode: .whitelist)
        let session = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: controls, includingPropertiesForKeys: nil).first)
        try "{\"state\":\"stopped\",\"updatedAt\":1,\"vpn\":0,\"direct\":0,\"unknown\":0,\"vpnObserved\":false}".write(to: session.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        store.phase = "connected"
        store.disconnect()
        XCTAssertEqual(store.phase, "idle")
        XCTAssertEqual(store.message, "已断开。")
    }
    func testUnexpectedRouteFailureAfterCleanupAllowsRetryOnlyAfterCompanyExit() async throws {
        try await verifyCompanyExitAndReconnect(lostSupervisor: false)
    }
    func testLostSupervisorCanReconnectAfterLateServiceProof() async throws {
        try await verifyCompanyExitAndReconnect(lostSupervisor: true)
    }
    private func verifyCompanyExitAndReconnect(lostSupervisor: Bool) async throws {
        _ = NSApplication.shared
        let root = try directory()
        let firstStatus = lostSupervisor
            ? #"{"state":"ready","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}"#
            : #"{"state":"failed","message":"DNS 保护失效","cleanupConfirmed":true,"updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}"#
        let runtime = try runtime(in: root, script: """
        if [ "$1" = service-route ]; then
            dir=${2%/*}
            if [ ! -f "$dir/../retry" ]; then
                touch "$dir/../retry"
                printf '%s\\n' '\(firstStatus)' > "$dir/status"
                exit 1
            fi
            printf '%s\\n' '{"state":"ready","updatedAt":2,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}' > "$dir/status"
            while [ -f "$dir/lease" ]; do sleep 0.05; done
            printf '%s\\n' '{"state":"stopped","updatedAt":3,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}' > "$dir/status"
            exit 0
        fi
        IFS= read -r request
        printf '%s\\n' '{"event":"ready","port":12345,"gateway":"192.0.2.1","addresses":[]}'
        while IFS= read -r ignored; do :; done
        """)
        let route = RouteClient(temporaryDirectory: root)
        let diagnostics = FaultDiagnostics(directory: root.appendingPathComponent("logs"))
        let transport = TransportClient(runtimeURL: runtime, diagnostics: diagnostics)
        let script = ServiceStatusScript(lostSupervisor ? [.value(.init(state: "ready", busy: true, cleanIdle: false))] : [],
                                         fallback: .init(state: "ready", cleanIdle: true))
        let service = NetworkServiceClient(statusReader: { _ in try await script.read() })
        let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: diagnostics, refreshRuntime: false,
                             transportClient: transport, routeClient: route, networkServiceClient: service)
        defer { route.stop(); transport.stop() }
        var actions: [String] = []
        let company = CompanyConnectionStore(actions: .init(
            start: { _, _, _, _ in }, prepare: { _, _ in },
            block: { generation in
                actions.append("block")
                try route.blockCompany(generation: generation)
            }, stop: { actions.append("stop") }))
        store.company = company
        company.connect(profile: VPNProfile(), primaryReady: true, controllerReserved: true, updateBlocked: false, secret: "fixture")
        let generation = company.generation
        var ready = TransportEvent(event: "ready")
        ready.companySocket = "/private/tmp/fixture.sock"; ready.companyPID = 42; ready.companyStartTime = 1
        company.handle(ready, generation: generation)
        company.routeState(.init(revision: 1, generation: generation.uuidString, state: "active"))
        XCTAssertEqual(company.phase, "connected")
        store.phase = "connected"
        try route.start(port: 12345, token: String(repeating: "x", count: 40), apps: [], gateway: "192.0.2.1", runtime: runtime, mode: .whitelist)
        try await waitUntil { !route.isRunning }
        XCTAssertEqual(actions, ["stop"], "The controller has already exited and cannot acknowledge a block")
        XCTAssertEqual(store.phase, lostSupervisor ? "cleanupPending" : "stopping")
        let earlyReads = await script.reads
        XCTAssertEqual(earlyReads, 0, "A local transport still owns the company socket")
        XCTAssertNotNil(store.updateSafetyState.blockingReason)
        company.handle(TransportEvent(event: "stopped"), generation: generation)
        store.handle(TransportEvent(event: "stopped"))
        if lostSupervisor {
            try await waitForServiceReads(1, script: script)
            try await waitUntil { !store.cleanupChecking }
            XCTAssertTrue(company.isRunning)
            XCTAssertFalse(company.hasLiveTransport)
            XCTAssertEqual(store.connectionControlState, .cleanupPending)
            XCTAssertFalse(store.menuBarControlPolicy.quickConnectEnabled)
            XCTAssertNotNil(store.updateSafetyState.blockingReason)
            store.connect()
            XCTAssertEqual(store.phase, "cleanupPending")
            store.finishStopping(now: .now.advanced(by: .seconds(3)))
            try await waitUntil { store.phase == "idle" }
            XCTAssertEqual(company.phase, "idle")
            XCTAssertFalse(store.isError)
        } else {
            XCTAssertEqual(store.phase, "failed")
            XCTAssertTrue(store.isError)
        }
        XCTAssertFalse(company.isRunning)
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.updateSafetyState.blockingReason)
        store.localReady = true
        store.configuration.profile.server = "https://vpn.example.invalid"
        store.configuration.profile.username = "isolated-fixture"
        store.password = "synthetic-password"
        store.connect()
        try await waitUntil { store.phase == "connected" }
        XCTAssertTrue(transport.isRunning && route.isRunning)
        store.disconnect()
        try await waitUntil { store.phase == "idle" && !route.isRunning && !transport.isRunning }
        _ = await diagnostics.export()
    }
    private func isolatedStore(status: ServiceStatusScript, repair: ServiceStatusScript) throws -> (AppStore, RouteClient) {
        _ = NSApplication.shared
        let root = try directory(), route = RouteClient(temporaryDirectory: root)
        let service = NetworkServiceClient(statusReader: { _ in try await status.read() },
                                           recoveryReader: { _ in try await repair.read() })
        let store = AppStore(dataDirectory: root, diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")),
                             refreshRuntime: false, routeClient: route, networkServiceClient: service)
        store.phase = "connected"
        return (store, route)
    }

    func testCleanupTimeoutNeverUnlocksAndManualRecheckRequiresProof() async throws {
        let status = ServiceStatusScript([.value(.init(state: "ready")), .value(.init(state: "ready", cleanIdle: true))])
        let repair = ServiceStatusScript()
        let (store, route) = try isolatedStore(status: status, repair: repair)
        store.configuration.profile.rememberPassword = true
        let failed = #"{"state":"failed","failureCode":"physical_network_changed","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}"#
        route.onSnapshot?(try JSONDecoder().decode(RouteSnapshot.self, from: Data(failed.utf8)))
        route.onState?("failed")
        XCTAssertFalse(store.networkRecoveryActive)
        try await waitUntil { store.canRetryCleanup }
        store.finishStopping(now: .now.advanced(by: .seconds(32)))
        store.finishStopping(now: .now.advanced(by: .seconds(60)))
        store.disconnect()
        XCTAssertEqual(store.phase, "cleanupPending")
        XCTAssertTrue(store.busy)
        XCTAssertFalse(store.connectionControlState.isWorking)
        XCTAssertNotNil(store.updateSafetyState.blockingReason)
        let reads = await status.reads
        XCTAssertEqual(reads, 1)
        store.retryCleanup()
        try await waitUntil { store.phase == "idle" }
        XCTAssertNil(store.updateSafetyState.blockingReason)
        let repairs = await repair.reads
        XCTAssertEqual(repairs, 0)
    }

    func testManualRecoveryNeedsFreshStatusAndNoDuplicateRequests() async throws {
        let residual = NetworkServiceStatus(state: "ready", cleanIdle: false, recoveryAvailable: true)
        let clean = NetworkServiceStatus(state: "ready", cleanIdle: true)
        let status = ServiceStatusScript([.value(residual), .value(residual), .value(.init(state: "ready", busy: true)), .value(clean)])
        let repair = ServiceStatusScript([.suspended])
        let (store, route) = try isolatedStore(status: status, repair: repair)
        route.onState?("serviceFailed")
        try await waitUntil { store.canRetryCleanup }
        let automaticRepairs = await repair.reads
        XCTAssertEqual(automaticRepairs, 0)
        store.retryCleanup()
        try await waitForServiceReads(1, script: repair)
        store.retryCleanup()
        XCTAssertFalse(store.canRetryCleanup)
        XCTAssertNotNil(store.updateSafetyState.blockingReason)
        await repair.resumeNext(clean)
        try await waitUntil { store.canRetryCleanup }
        XCTAssertEqual(store.phase, "cleanupPending", "The repair reply cannot override a newly busy service")
        let repairs = await repair.reads
        XCTAssertEqual(repairs, 1)
        store.retryCleanup()
        try await waitUntil { store.phase == "idle" }
        XCTAssertNil(store.updateSafetyState.blockingReason)
    }

    func testResidualRepairFailureAndPermanentQuarantineStayFenced() async throws {
        let status = ServiceStatusScript(fallback: .init(state: "ready", cleanIdle: false, recoveryAvailable: true))
        let repair = ServiceStatusScript([.failure])
        let (store, route) = try isolatedStore(status: status, repair: repair)
        route.onState?("serviceFailed")
        try await waitUntil { store.canRetryCleanup }
        store.retryCleanup()
        try await waitUntil { store.canRetryCleanup }
        XCTAssertTrue(store.statusSubtitle.contains("导出诊断"))
        XCTAssertEqual(store.phase, "cleanupPending")
        store.recoveryRequired = true
        store.retryCleanup()
        XCTAssertFalse(store.canRetryCleanup)
        XCTAssertNotNil(store.updateSafetyState.blockingReason)
        let repairs = await repair.reads
        XCTAssertEqual(repairs, 1)
    }

    func testLateRouteExitRetainsOwnershipPastPresentationDeadline() throws {
        let root = try directory()
        let runtime = try runtime(in: root, script: "exec /bin/sleep 60\n")
        let route = RouteClient(temporaryDirectory: root)
        let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")), refreshRuntime: false, routeClient: route)
        try route.start(port: 12345, token: String(repeating: "x", count: 40), apps: [], gateway: "192.0.2.1", runtime: runtime, mode: .whitelist)
        let session = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("gcc-") })
        func snapshot(_ state: String) throws {
            let status = #"{"state":"\#(state)","updatedAt":1,"vpn":0,"direct":0,"unknown":0,"vpnObserved":false}"#
            try status.write(to: session.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        }
        try snapshot("ready")
        store.phase = "connected"
        store.disconnect()
        store.finishStopping(now: .now.advanced(by: .seconds(26)))
        XCTAssertTrue(route.isRunning)
        XCTAssertEqual(store.connectionControlState, .cleanupPending)
        XCTAssertFalse(store.canRetryCleanup)
        XCTAssertNotNil(store.updateSafetyState.blockingReason)
        try snapshot("stopped")
        route.stop()
        XCTAssertFalse(route.isRunning)
        XCTAssertEqual(store.phase, "idle")
        XCTAssertNil(store.updateSafetyState.blockingReason)
    }

    func testModalQuitWaitsForActualChildExitWithoutMainActorCallbacks() throws {
        _ = NSApplication.shared
        let root = try directory()
        let runtime = try runtime(in: root, script: "cat >/dev/null\nexec /bin/sleep 0.35\n")
        try verifyFixtureStartup(runtime)
        let diagnostics = FaultDiagnostics(directory: root.appendingPathComponent("logs"))
        let transport = TransportClient(runtimeURL: runtime, diagnostics: diagnostics)
        let service = NetworkServiceClient(statusReader: { _ in .init(state: "ready", cleanIdle: true) })
        let store = AppStore(dataDirectory: root, diagnostics: diagnostics, refreshRuntime: false,
                             transportClient: transport, networkServiceClient: service)
        try transport.startProxy(port: 12345, token: "fixture", rules: [])
        store.phase = "connected"
        store.disconnect(source: .appTermination)
        XCTAssertTrue(transport.childIsRunning)
        var result: Bool?
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        store.waitForTermination(until: deadline) { result = $0 }
        // Simulate NSApplication.terminateLater without draining Task @MainActor.
        while result == nil && ContinuousClock.now < deadline {
            RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertEqual(result, true)
        XCTAssertFalse(transport.childIsRunning)
    }

    func testOrdinaryQuitWaitsForCleanIdleAndDoesNotUnlockOnTimeout() async throws {
        let status = ServiceStatusScript([.value(.init(state: "ready", busy: true)), .value(.init(state: "ready", cleanIdle: true))])
        let (store, _) = try isolatedStore(status: status, repair: ServiceStatusScript())
        XCTAssertTrue(store.needsTerminationWait)
        store.disconnect(source: .appTermination)
        let clean = await withCheckedContinuation { continuation in
            store.waitForTermination(until: .now.advanced(by: .seconds(3))) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(clean)
        XCTAssertFalse(store.needsTerminationWait)
        let reads = await status.reads
        XCTAssertEqual(reads, 2)

        let stalled = ServiceStatusScript([.suspended])
        let (blocked, route) = try isolatedStore(status: stalled, repair: ServiceStatusScript())
        route.onState?("serviceFailed")
        try await waitForServiceReads(1, script: stalled)
        let timedOut = await withCheckedContinuation { continuation in
            blocked.waitForTermination(until: .now.advanced(by: .milliseconds(25))) { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(timedOut)
        XCTAssertEqual(blocked.phase, "cleanupPending")
        XCTAssertNotNil(blocked.updateSafetyState.blockingReason)
        await stalled.resumeNext(.init(state: "ready", busy: true))
        try await waitUntil { !blocked.cleanupChecking }
    }

    func testCompanyStopRequiresConfirmedControllerTeardown() throws {
        for (outcome, confirmed) in [("stopped", false), ("failed", true), ("failed", false)] {
            let root = try directory()
            let runtime = try runtime(in: root, script: "exec /bin/sleep 60\n")
            let controls = root.appendingPathComponent("controls")
            try FileManager.default.createDirectory(at: controls, withIntermediateDirectories: true)
            let route = RouteClient(temporaryDirectory: controls)
            let store = AppStore(dataDirectory: root.appendingPathComponent("data"), diagnostics: FaultDiagnostics(directory: root.appendingPathComponent("logs")), refreshRuntime: false, routeClient: route)
            var actions: [String] = []
            let company = CompanyConnectionStore(actions: .init(start: { _, _, _, _ in actions.append("start") }, prepare: { _, _ in actions.append("prepare") }, block: { _ in actions.append("block") }, stop: { actions.append("stop") }), ackTimeoutTicks: 2)
            store.company = company
            company.connect(profile: VPNProfile(), primaryReady: true, controllerReserved: true, updateBlocked: false, secret: "fixture")
            let generation = company.generation
            var ready = TransportEvent(event: "ready")
            ready.companySocket = "/private/tmp/fixture.sock"; ready.companyPID = 42; ready.companyStartTime = 1
            company.handle(ready, generation: generation)
            company.routeState(.init(revision: 1, generation: generation.uuidString, state: "active"))
            try route.start(port: 12345, token: String(repeating: "x", count: 40), apps: [], gateway: "192.0.2.1", runtime: runtime, mode: .whitelist)
            let session = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: controls, includingPropertiesForKeys: nil).first)
            let proof = confirmed ? "\"cleanupConfirmed\":true," : ""
            try "{\(proof)\"state\":\"\(outcome)\",\"updatedAt\":1,\"vpn\":0,\"direct\":0,\"unknown\":0,\"vpnObserved\":false}".write(to: session.appendingPathComponent("status"), atomically: true, encoding: .utf8)
            store.phase = "connected"
            store.disconnect()
            if outcome == "stopped" || confirmed {
                XCTAssertEqual(company.phase, "stopping")
                XCTAssertEqual(actions, ["start", "prepare", "block", "stop"])
                company.handle(TransportEvent(event: "stopped"), generation: generation)
                store.handle(TransportEvent(event: "stopped"))
                XCTAssertFalse(company.isRunning)
                XCTAssertEqual(store.phase, confirmed ? "failed" : "idle")
            } else {
                XCTAssertEqual(actions, ["start", "prepare", "block", "stop"])
                XCTAssertEqual(company.phase, "quarantined")
                XCTAssertFalse(store.canRetryCleanup)
                company.handle(TransportEvent(event: "stopped"), generation: generation)
                store.finishStopping()
                XCTAssertEqual(store.phase, "cleanupPending")
                XCTAssertEqual(company.phase, "quarantined")
                XCTAssertNotNil(store.updateSafetyState.blockingReason)
                company.primaryStopped() // Explicit fixture cleanup after assertions.
            }
            route.stop()
        }
    }

}
