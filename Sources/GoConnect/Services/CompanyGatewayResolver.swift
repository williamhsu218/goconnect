import Foundation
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

    static func reservation(_ company: CompanyConnectionConfiguration, configuration: Configuration, primaryNode: SubscriptionNode?) throws -> CompanyReservation {
        // Off can keep a dormant, validated scope so the user can switch on
        // the existing primary without DNS lookups or a gateway route.
        var checked = company
        if checked.accessMode == .off { checked.accessMode = .direct }
        let value = try checked.validated(in: configuration)
        guard let primaryNode, ["hysteria2", "vless"].contains(primaryNode.type),
              primaryNode.proxy["type"] == .string(primaryNode.type) else {
            throw CompanyConnectionError.invalid("公司副连接需要 HY2 或 VLESS 主线路，请检查所选订阅节点。")
        }
        // The service uses the same authenticated, interface-bound CONNECT
        // path for every line. Never query an unused gateway while starting
        // the primary, including when the saved default is a host name.
        let line = configuration.connections.first { $0.id == value.companyProfileID && $0.subscription == nil }
        let gateway: (host: String, port: UInt16)? = line.flatMap { try? endpoint($0.profile) }.flatMap { endpoint in
            guard !endpoint.host.contains(":"), let rule = try? DomainRule(endpoint.host),
                  rule.domain == endpoint.host else { return nil }
            return endpoint
        }
        if company.accessMode == .vpn && gateway == nil {
            throw CompanyConnectionError.invalid("公司网关配置无效。")
        }
        var result = CompanyReservation(networks: value.networks, domains: value.domains, dnsServers: value.dnsServers,
                                        gatewayHost: gateway?.host ?? "", gatewayPort: gateway?.port ?? 0, gatewayIPs: [])
        result.accessMode = company.accessMode
        if let gateway {
            result.alternateGateways = alternateGateways(in: configuration, excluding: gateway.host, port: gateway.port)
        }
        return result
    }
}
