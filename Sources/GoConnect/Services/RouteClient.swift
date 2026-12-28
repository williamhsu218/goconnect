import AppKit
import GoConnectCore

@MainActor
final class RouteClient {
    private var directory: URL?
    private var serviceProcess: Process?
    private var heartbeat: Timer?
    private var leaseHeartbeat: RouteLeaseHeartbeat?
    private var stopping = false
    private var lastState = ""
    private let temporaryDirectory: URL
    init(temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        self.temporaryDirectory = temporaryDirectory
    }
    private(set) var companyState: CompanyRouteState?
    private var pendingCompanyBlock: String?
    private var pendingCompanyCommit: String?
    var companySocketPath: String? { directory?.appendingPathComponent("company.sock").path }
    var onState: ((String) -> Void)?
    var onSnapshot: ((RouteSnapshot) -> Void)?
    var isRunning: Bool { directory != nil }

    /// The controller accepts at most 64 KiB. Optional gateways must never
    /// displace the primary routing rules or the saved company reservation.
    static func encodeSession(_ session: inout RouteSession) throws -> Data {
        let encoder = JSONEncoder()
        var data = try encoder.encode(session)
        // Optional diagnostic metadata must not displace a routing rule or gateway.
        if data.count > RouteSession.maximumBytes, session.nodeProtocol != nil {
            session.nodeProtocol = nil
            data = try encoder.encode(session)
        }
        while data.count > RouteSession.maximumBytes, var gateways = session.company?.alternateGateways, !gateways.isEmpty {
            gateways.removeLast()
            session.company?.alternateGateways = gateways.isEmpty ? nil : gateways
            data = try encoder.encode(session)
        }
        if data.count > RouteSession.maximumBytes, session.company?.accessMode == .off {
            session.company = nil
            data = try encoder.encode(session)
        }
        guard data.count <= RouteSession.maximumBytes else {
            throw CompanyConnectionError.invalid("分流配置过大，请精简规则后重试。")
        }
        return data
    }

    /// Use the same encoder and limits before a user-approved restart. Reserve
    /// space for the as-yet unknown gateway, port and interface binding.
    func preflight(_ value: Configuration, company: CompanyReservation?, ruleSet: RuleSetManifest? = nil) throws {
        let line = value.activeConnection
        let paths = try ApplicationRoutingSupport.routingPaths(for: value.routingApplications)
        let directPaths = value.routingMode == .whitelist
            ? try ApplicationRoutingSupport.directRoutingPaths(for: value.excludedApplications) : []
        let parent = company == nil ? temporaryDirectory : URL(fileURLWithPath: "/private/tmp")
        var session = RouteSession(ownerPID: ProcessInfo.processInfo.processIdentifier,
                                   controlDirectory: parent.appendingPathComponent("gcc-00000000").path,
                                   token: String(repeating: "x", count: 72), socksPort: .max, appPaths: paths,
                                   gateway: String(repeating: "0", count: 45), routingMode: value.routingMode,
                                   directDomains: value.effectiveDirectDomains)
        session.company = company
        session.ruleSet = ruleSet
        session.directAppPaths = directPaths
        if line.usesDirectAppDNS { session.directAppDNS = true }
        if line.usesCompanyRoutes { session.remoteNetworks = try RemoteNetwork.validated(line.remoteNetworks) }
        if line.subscription != nil { session.boundGateway = BoundGateway(interface: String(repeating: "x", count: 15), port: .max) }
        _ = try Self.encodeSession(&session)
    }

    @discardableResult
    func start(port: UInt16, token: String, apps: [AllowedApplication], gateway: String, runtime: URL, mode: RoutingMode, directDomains: [DomainRule] = [], remoteNetworks: [String] = [], remoteExcluded: [String] = [], company: CompanyReservation? = nil, directApps: [AllowedApplication] = [], boundGateway: BoundGateway? = nil, directAppDNS: Bool = false, ruleSet: RuleSetSnapshot? = nil, nodeProtocol: String = "anyconnect") throws -> CompanyReservation? {
        let paths = try ApplicationRoutingSupport.routingPaths(for: apps)
        let directPaths: [String]
        if mode == .whitelist {
            directPaths = try ApplicationRoutingSupport.directRoutingPaths(for: directApps)
        } else {
            directPaths = []
        }
        guard directory == nil else { throw CocoaError(.executableLoad) }
        let parent = company == nil ? temporaryDirectory : URL(fileURLWithPath: "/private/tmp")
        let dir = parent.appendingPathComponent("gcc-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        directory = dir; stopping = false; lastState = ""
        do {
            var session = RouteSession(ownerPID: ProcessInfo.processInfo.processIdentifier, controlDirectory: dir.path,
                                       token: token, socksPort: port, appPaths: paths, gateway: gateway, routingMode: mode, directDomains: directDomains)
            session.company = company
            session.boundGateway = boundGateway
            session.nodeProtocol = nodeProtocol
            session.directAppPaths = directPaths
            if mode == .global, directAppDNS, !paths.isEmpty { session.directAppDNS = true }
            session.remoteNetworks = try RemoteNetwork.validated(remoteNetworks)
            session.remoteExcluded = try RemoteNetwork.validated(remoteExcluded)
            if let ruleSet {
                let rules = dir.appendingPathComponent("direct-rules.txt")
                try ruleSet.data.write(to: rules, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rules.path)
                session.ruleSet = ruleSet.manifest
            }
            let url = dir.appendingPathComponent("session.json")
            try Self.encodeSession(&session).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let lease = dir.appendingPathComponent("lease")
            try Data(token.utf8).write(to: lease, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lease.path)
            leaseHeartbeat = try RouteLeaseHeartbeat(lease: lease)
            let p = Process(); p.executableURL = runtime.appendingPathComponent("bin/GoConnectTransport")
            p.arguments = ["service-route", url.path]
            p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            p.terminationHandler = { [weak self] _ in Task { @MainActor in self?.tick() } }
            try p.run(); serviceProcess = p
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                // This timer runs only on the main RunLoop. A native modal
                // panel pumps that loop without draining queued main-actor
                // tasks, so acknowledge its responsiveness synchronously.
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
            heartbeat = timer
            return session.company
        } catch { cleanup(); throw error }
    }
    private func tick() {
        guard let dir = directory else { return }
        if !stopping { leaseHeartbeat?.ownerResponded() }
        // Sample liveness first. If the supervisor exits during this read,
        // its termination callback must get a chance to read the final status.
        let supervisorExited = serviceProcess?.isRunning == false
        let snapshot = (try? Data(contentsOf: dir.appendingPathComponent("status"))).flatMap { try? JSONDecoder().decode(RouteSnapshot.self, from: $0) }
        if let snapshot {
            companyState = snapshot.company
            if let company = companyState, let block = pendingCompanyBlock {
                if company.state == "blocked", company.generation == block { pendingCompanyBlock = nil }
                else { try? sendCompany(action: "block", generation: block) }
            }
            if pendingCompanyBlock == nil, let company = companyState, company.state == "prepared", company.generation == pendingCompanyCommit {
                // Retry with the current revision until the controller acknowledges active.
                try? sendCompany(action: "commit", generation: company.generation)
            }
            if let company = companyState, company.state == "active", company.generation == pendingCompanyCommit {
                pendingCompanyCommit = nil
            }
            onSnapshot?(snapshot)
        }
        let state = snapshot?.state ?? ""
        if state == "stopped" || state == "failed" {
            let outcome = state
            cleanup(); onState?(outcome); return
        }
        if supervisorExited {
            let supervisorStarted = FileManager.default.fileExists(atPath: dir.appendingPathComponent("status").path)
            let outcome = stopping && !supervisorStarted ? "stopped" : "serviceFailed"
            // Revoke the supervisor lease even if its last snapshot still says ready.
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("lease"))
            cleanup(); onState?(outcome); return
        }
        if state == "ready", !stopping, state != lastState { lastState = state; onState?(state) }
    }
    func prepareCompany(_ claim: CompanyBackendClaim, generation: UUID) throws {
        guard let state = companyState, ["blocked", "failed"].contains(state.state), !stopping else {
            throw CompanyConnectionError.invalid("公司出口尚未预留或正在停止。")
        }
        pendingCompanyCommit = generation.uuidString
        do { try sendCompany(action: "prepare", generation: generation.uuidString, backend: claim) }
        catch { pendingCompanyCommit = nil; throw error }
    }
    func blockCompany(generation: UUID) throws {
        pendingCompanyCommit = nil
        pendingCompanyBlock = generation.uuidString
        try sendCompany(action: "block", generation: generation.uuidString)
    }
    func selectCompanyAccess(_ mode: CompanyAccessMode, approvals: [CompanyLocalApproval], request: UUID) throws {
        guard let state = companyState, state.accessMode != nil,
              pendingCompanyBlock == nil, pendingCompanyCommit == nil,
              ["blocked", "failed", "off", "direct"].contains(state.state) else {
            throw CompanyConnectionError.invalid("请等待当前副线路完全断开。")
        }
        try sendCompany(action: "access", generation: request.uuidString, mode: mode, approvals: approvals)
    }
    private func sendCompany(action: String, generation: String, backend: CompanyBackendClaim? = nil,
                             mode: CompanyAccessMode? = nil, approvals: [CompanyLocalApproval] = []) throws {
        struct Command: Encodable { let expectedRevision: UInt64; let generation, action: String; let backend: CompanyBackendClaim?; let accessMode: CompanyAccessMode?; let localApprovals: [CompanyLocalApproval]? }
        guard let directory, let state = companyState, !stopping else { throw CompanyConnectionError.invalid("公司控制会话已结束。") }
        let url = directory.appendingPathComponent("company-command.json")
        try JSONEncoder().encode(Command(expectedRevision: state.revision, generation: generation, action: action, backend: backend, accessMode: mode, localApprovals: approvals.isEmpty ? nil : approvals)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func stop() {
        guard let dir = directory else { return }
        stopping = true
        leaseHeartbeat?.stop(); leaseHeartbeat = nil
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("lease"))
        // A started worker exits via its lease; a pending client can close its socket.
        let supervisorStarted = FileManager.default.fileExists(atPath: dir.appendingPathComponent("status").path)
        if !supervisorStarted, serviceProcess?.isRunning == true { serviceProcess?.terminate() }
        tick()
    }
    private func cleanup() {
        leaseHeartbeat?.stop(); leaseHeartbeat = nil
        heartbeat?.invalidate(); heartbeat = nil
        if serviceProcess?.isRunning == true { serviceProcess?.terminate() }
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil; serviceProcess = nil; lastState = ""; companyState = nil; pendingCompanyCommit = nil; pendingCompanyBlock = nil
    }
}
