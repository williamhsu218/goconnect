import Foundation
import Darwin
import GoConnectCore

enum CompanyGatewayResolver {
    private static func endpoint(_ profile: VPNProfile) throws -> (host: String, port: UInt16) {
        guard let url = URLComponents(string: try profile.validatedServer()), let host = url.host else {
            throw CompanyConnectionError.invalid("公司网关配置无效。")
        }
        return (host.lowercased(), UInt16(url.port ?? 443))
    }

    /// Capture authorities only. Unused lines must never cause DNS requests, host routes,
    /// or a failed primary connection. Accounts on the same server share one authority.
    static func alternateGateways(in configuration: Configuration, excluding host: String, port: UInt16) -> [CompanyGateway]? {
        var gateways: [CompanyGateway] = []
        for line in configuration.connections where line.subscription == nil && line.id != configuration.activeProfileID {
            guard let target = try? endpoint(line.profile), target != (host, port),
                  let rule = try? DomainRule(target.host), rule.domain == target.host, !target.host.contains(":"),
                  !gateways.contains(where: { ($0.host, $0.port) == target }) else { continue }
            gateways.append(CompanyGateway(host: target.host, port: target.port))
        }
        return gateways.isEmpty ? nil : gateways
    }

    static func proxyToken(for profile: VPNProfile, in reservation: CompanyReservation, defaultToken: String) throws -> String {
        let target = try endpoint(profile)
        if target == (reservation.gatewayHost.lowercased(), reservation.gatewayPort) { return defaultToken }
        guard let gateway = reservation.alternateGateways?.first(where: { ($0.host, $0.port) == target }) else {
            throw CompanyConnectionError.invalid("本次主连接未预留此公司网关，请选择其他线路或重新连接主线路。")
        }
        return gateway.proxyToken
    }

    static func reservation(_ company: CompanyConnectionConfiguration, configuration: Configuration, primaryNode: SubscriptionNode?) async throws -> CompanyReservation {
        let value = try company.validated(in: configuration)
        guard let primaryNode, ["hysteria2", "vless"].contains(primaryNode.type),
              primaryNode.proxy["type"] == .string(primaryNode.type) else {
            throw CompanyConnectionError.invalid("公司副连接需要 HY2 或 VLESS 主线路，请检查所选订阅节点。")
        }
        guard let id = value.companyProfileID, let profile = configuration.connections.first(where: { $0.id == id })?.profile else {
            throw CompanyConnectionError.invalid("公司网关配置无效。")
        }
        let (host, port) = try endpoint(profile)
        let ips: [String] = try await Task.detached {
            var hints = addrinfo(); hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM; hints.ai_protocol = IPPROTO_TCP
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
                throw CompanyConnectionError.invalid("无法预解析公司网关，请检查服务器地址。")
            }
            defer { freeaddrinfo(first) }
            var found: [String] = [], cursor: UnsafeMutablePointer<addrinfo>? = first
            while let item = cursor {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(item.pointee.ai_addr, item.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buffer)
                    if !found.contains(ip) { found.append(ip) }
                }
                cursor = item.pointee.ai_next
            }
            guard !found.isEmpty, found.count <= 4 else { throw CompanyConnectionError.invalid("公司网关须有 1–4 个可批准的 IPv4 地址。") }
            return found
        }.value
        var reservation = CompanyReservation(networks: value.networks, domains: value.domains, dnsServers: value.dnsServers,
                                             gatewayHost: host, gatewayPort: port, gatewayIPs: ips)
        reservation.alternateGateways = alternateGateways(in: configuration, excluding: host, port: port)
        return reservation
    }
}
