import Darwin
import Foundation
import GoConnectCore

struct CompanyAccessChange {
    let id = UUID()
    let target: CompanyAccessMode
    let approvals: [CompanyLocalApproval]
    var deadline = ContinuousClock.now.advanced(by: .seconds(25))
    var sent = false
}

// This list is a preview for the confirmation dialog. The network service
// independently checks the real interface and all OS routes before applying it.
enum CompanyLocalRoutes {
    static func candidates(_ networks: [String]) -> [CompanyLocalApproval] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [(String, String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let link = cursor {
            let item = link.pointee
            cursor = item.ifa_next
            guard let raw = item.ifa_addr, raw.pointee.sa_family == AF_INET, let mask = item.ifa_netmask,
                  item.ifa_flags & UInt32(IFF_UP) != 0, item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            let name = String(cString: item.ifa_name)
            guard name.range(of: "^(en|bridge|bond|vnic|vmnet)[0-9]{1,5}$", options: .regularExpression) != nil else { continue }
            let addr = UnsafeRawPointer(raw).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr.bigEndian
            let bits = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr.nonzeroBitCount
            let text = [24,16,8,0].map { String((addr >> $0) & 255) }.joined(separator: ".")
            addresses.append((name, "\(text)/\(bits)"))
        }
        return candidates(networks, addresses: addresses)
    }

    static func candidates(_ networks: [String], addresses: [(String, String)]) -> [CompanyLocalApproval] {
        func prefix(_ s: String) -> (UInt32, Int)? {
            let parts = s.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let bits = Int(parts[1]), (1...32).contains(bits) else { return nil }
            var ipv4 = in_addr()
            guard inet_pton(AF_INET, String(parts[0]), &ipv4) == 1 else { return nil }
            return (ipv4.s_addr.bigEndian, bits)
        }
        return networks.compactMap { network in
            guard let (ip, bits) = prefix(network) else { return nil }
            let matches = addresses.filter { _, address in
                guard let (base, mask) = prefix(address), mask <= bits else { return false }
                return ((base ^ ip) >> (32 - mask)) == 0
            }
            guard matches.count == 1, let match = matches.first else { return nil }
            return CompanyLocalApproval(network: network, interface: match.0, address: match.1)
        }
    }
}

extension AppStore {
    var hasCompanyScope: Bool { hasCompanyScope(in: configuration) }

    func hasCompanyScope(in value: Configuration) -> Bool {
        companyConfiguration.primaryProfileID == value.activeProfileID &&
            value.activeConnection.subscription != nil && !companyConfiguration.networks.isEmpty
    }

    var hasCompanyAccessSession: Bool {
        companyReservation != nil && routeSnapshot?.company != nil && ["connected", "reconnecting"].contains(phase)
    }

    var companyAccessMode: CompanyAccessMode {
        if hasCompanyAccessSession, let mode = routeSnapshot?.company?.accessMode { return mode }
        return companyConfiguration.accessMode
    }

    var canChooseCompanyAccess: Bool {
        if !busy { return canEditCompanyConnectionSettings && hasCompanyScope }
        return hasCompanyAccessSession && routeSnapshot?.company?.accessMode != nil &&
            companyAccessChange == nil && companyControlsReady && !company.busy &&
            (!company.isRunning || company.phase == "connected")
    }

    var companyLocalCandidates: [CompanyLocalApproval] {
        discoverCompanyLocalRoutes(companyConfiguration.networks)
    }

    func approveCompanyLocal(_ entries: [CompanyLocalApproval]) {
        guard !busy, entries.isEmpty || entries == companyLocalCandidates, entries.count < companyConfiguration.networks.count else { return }
        companyLocalApproval = entries
        companyAccessIssue = nil
    }

    func chooseCompanyAccess(_ target: CompanyAccessMode, approvals: [CompanyLocalApproval] = []) {
        guard canChooseCompanyAccess, target != companyAccessMode else { return }
        companyAccessIssue = nil
        let local = target == .vpn ? companyLocalCandidates : []
        guard local == approvals, local.count < companyConfiguration.networks.count else {
            companyAccessIssue = "本地网络已改变或所有网段均在本地，请检查公司范围。"
            return
        }
        var value = companyConfiguration
        value.accessMode = target
        do {
            value = try value.validated(in: configuration)
            if !hasCompanyAccessSession {
                try companyFile.save(value)
                companyConfiguration = value
                companyLocalApproval = approvals
                return
            }
            guard let reservation = companyReservation, reservation.networks == value.networks,
                  reservation.domains == value.domains, reservation.dnsServers == value.dnsServers,
                  target != .vpn || !reservation.gatewayHost.isEmpty else {
                throw CompanyConnectionError.invalid("本次未预留该公司范围或网关，请先在设置中配置。")
            }
            companyAccessChange = CompanyAccessChange(target: target, approvals: approvals)
            if company.isRunning { company.disconnect() }
            advanceCompanyAccess()
        } catch { companyAccessIssue = error.localizedDescription }
    }

    func advanceCompanyAccess() {
        guard var change = companyAccessChange else { return }
        guard companyControlsReady, let state = routeSnapshot?.company, !recoveryRequired else {
            companyAccessChange = nil
            companyAccessIssue = "主连接状态已变化，访问方式以服务回报为准。"
            return
        }
        if state.accessRequest == change.id.uuidString {
            companyAccessChange = nil
            companyAccessIssue = state.accessError ?? (state.accessMode == change.target ? nil : "服务未确认访问方式。")
            return
        }
        guard ContinuousClock.now < change.deadline, company.phase != "quarantined" else {
            companyAccessChange = nil
            companyAccessIssue = "未确认访问方式切换完成，请检查连接状态。"
            return
        }
        guard !change.sent, !company.isRunning, !company.busy,
              ["blocked", "failed", "off", "direct"].contains(state.state) else { return }
        do {
            try sendCompanyAccess(change)
            change.sent = true
            change.deadline = .now.advanced(by: .seconds(15))
            companyAccessChange = change
        } catch {
            companyAccessChange = nil
            companyAccessIssue = error.localizedDescription
        }
    }
}
