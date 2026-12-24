import Foundation

public struct DomainRule: Codable, Equatable, Identifiable, Sendable {
    public static let maximumCount = 512
    public var domain: String
    public var includeSubdomains: Bool
    public var id: String { domain }
    public var isAddress: Bool { DirectAddress.canonical(domain) != nil }
    public init(_ input: String, includeSubdomains: Bool = true) throws {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let address = DirectAddress.canonical(value) {
            domain = address; self.includeSubdomains = false; return
        }
        if value.hasPrefix("*.") { value.removeFirst(2) }
        if value.hasSuffix(".") { value.removeLast() }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard value.utf8.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }), !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { throw DomainRuleError.invalid }
        domain = value; self.includeSubdomains = includeSubdomains
    }

    public static func validated(_ rules: [DomainRule]) throws -> [DomainRule] {
        guard rules.count <= maximumCount else { throw ConfigurationError.invalidDomainRules }
        let normalized = try rules.map { try DomainRule($0.domain, includeSubdomains: $0.includeSubdomains) }
        guard Set(normalized.map(\.domain)).count == normalized.count else {
            throw ConfigurationError.invalidDomainRules
        }
        // A long list can exceed the wire limit even when the count fits.
        // RouteClient also checks the complete session, including paths and gateways.
        guard try JSONEncoder().encode(normalized).count <= RouteSession.maximumBytes else {
            throw ConfigurationError.domainRulesTooLarge
        }
        return normalized
    }
}
public enum DomainRuleError: LocalizedError {
    case invalid
    public var errorDescription: String? { "请输入域名、IP 或 CIDR，例如 example.com、192.168.2.10、10.211.55.0/24；不含协议和端口，不支持默认路由、回环或组播。" }
}

public struct SubscriptionSelection: Codable, Hashable, Sendable {
    public var subscriptionID: UUID
    public var nodeName: String
    public init(subscriptionID: UUID, nodeName: String) {
        self.subscriptionID = subscriptionID
        self.nodeName = nodeName
    }
}
