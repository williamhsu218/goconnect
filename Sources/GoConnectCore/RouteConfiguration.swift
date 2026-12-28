import Foundation

/// Reported by the local transport only after it has scoped the outer socket.
public struct BoundGateway: Codable, Sendable, Equatable {
    public let interface: String
    public let port: UInt16
    public init(interface: String, port: UInt16) {
        self.interface = interface
        self.port = port
    }
}

public struct RouteSession: Codable {
    public static let maximumBytes = 65_536
    public var boundGateway: BoundGateway?
    public var nodeProtocol: String?
    public var company: CompanyReservation?
    public var transparentRouting = true
    public var remoteNetworks: [String] = []
    public var remoteExcluded: [String] = []
    public var liveRouting = true
    public var ownerPID: Int32
    public var controlDirectory: String
    public var token: String
    public var socksPort: UInt16
    public var appPaths: [String]
    public var directAppPaths: [String] = []
    public var directAppDNS: Bool?
    public var ruleSet: RuleSetManifest?
    public var gateway: String
    public var routingMode: RoutingMode
    public var directDomains: [DomainRule]
    public init(ownerPID: Int32, controlDirectory: String, token: String, socksPort: UInt16,
                appPaths: [String], gateway: String, routingMode: RoutingMode = .whitelist, directDomains: [DomainRule] = []) {
        self.ownerPID = ownerPID; self.controlDirectory = controlDirectory; self.token = token
        self.socksPort = socksPort
        self.appPaths = appPaths; self.gateway = gateway
        self.routingMode = routingMode; self.directDomains = directDomains
    }
}

public enum ShellQuote {
    public static func argument(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    public static func appleScriptString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r") + "\""
    }
}
