import CryptoKit
import Foundation

public enum RuleSetFormat: String, Codable, CaseIterable, Sendable {
    /// Plain domains include subdomains in GoConnect lists. In Mihomo domain
    /// payloads an unprefixed hostname is exact. Never silently broaden it.
    case addresses, mihomo

    public var title: String { self == .addresses ? "地址清单" : "Mihomo 规则集" }
}

public enum DomesticRuleSet: String, CaseIterable, Sendable {
    case geosite, geoip
    public var name: String { self == .geosite ? "国内域名 · GeoSite CN" : "国内 IP · GeoIP CN" }
    public var source: String {
        "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/\(rawValue)/cn.list"
    }
}

public enum RuleSetError: LocalizedError, Equatable {
    case invalidName, duplicate, invalidURL, unavailable, invalidLine(Int), invalidCache, empty, limit, wrongKind, referenced

    public var errorDescription: String? {
        switch self {
        case .invalidName: "请填写 1–64 字的规则集名称。"
        case .duplicate: "名称或来源已存在，请修改已有规则集。"
        case .invalidURL: "请使用公开的 HTTPS 文件直链，不含账号、端口、查询参数或片段。"
        case .unavailable: "下载失败。请核对公开直链和网络。不会跟随跳转，原规则仍保留。"
        case .invalidLine(let number): "第 \(number) 行格式不支持。只接受直连域名、IP 或网段，未导入任何内容。"
        case .invalidCache: "共享规则缺失或内容已变化。请重新更新或取消勾选，再连接。"
        case .empty: "没有可用的直连规则。"
        case .limit: "最多保存 32 组。单次导入和每条线路合计最多 24 万条、8 MiB。"
        case .wrongKind: "国内规则源返回了不匹配的内容，已保留原规则。"
        case .referenced: "仍有线路使用这组规则，请先在这些线路取消勾选。"
        }
    }
}

/// Only a compact index is saved in configuration.json. Connection profiles
/// refer to the same snapshot by ID, so edits propagate without copying rules.
public struct DirectRuleSet: Equatable, Codable, Identifiable, Sendable {
    public static let maximumSets = 32
    public static let maximumBytes = 8 * 1024 * 1024
    public static let maximumEntries = 240_000

    public let id: UUID
    public let name: String
    public let source: String?
    public let format: RuleSetFormat
    public let updated: Int64
    public let domains: Int
    public let addresses: Int
    public let bytes: Int
    public let digest: String
    public var count: Int { domains + addresses }
    public var preset: DomesticRuleSet? { DomesticRuleSet.allCases.first { $0.source == source } }

    public static func checkSource(_ value: String) throws {
        guard value.utf8.count <= 2048, value.hasPrefix("https://"),
              let url = URLComponents(string: value), let host = url.host?.lowercased(),
              let authority = value.dropFirst(8).split(separator: "/", maxSplits: 1).first,
              authority.lowercased() == host, let name = try? DomainRule(host), !name.isAddress, name.domain == host,
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, !url.path.isEmpty,
              !value.contains("\\"), value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { throw RuleSetError.invalidURL }
    }

    public func validate() throws {
        guard !name.isEmpty, name.count <= 64, name.utf8.count <= 256,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { throw RuleSetError.invalidName }
        if let source { try Self.checkSource(source) }
        guard (0...Self.maximumEntries).contains(domains), (0...Self.maximumEntries).contains(addresses),
              (1...Self.maximumEntries).contains(count), (1...Self.maximumBytes).contains(bytes),
              digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw RuleSetError.invalidCache
        }
        if let preset {
            guard format == .mihomo, preset == .geosite ? addresses == 0 : domains == 0 else { throw RuleSetError.wrongKind }
        }
    }
}

public struct RuleSetManifest: Codable, Equatable, Sendable {
    public let bytes: Int
    public let entries: Int
    public let sha256: String
}

public struct RuleSetSnapshot: Equatable, Sendable {
    public let manifest: RuleSetManifest
    public let data: Data

    /// The cache contains normalized, lower-case ASCII lines. Scan just
    /// enough bytes to return the first matches, even in a multi-MiB list.
    public static func matches(in data: Data, query: String, limit: Int = 12) -> [String] {
        let term = Data(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().utf8)
        var lines = [String]()
        var start = data.startIndex
        while start < data.endIndex, lines.count < limit {
            let line: Data.Index
            if term.isEmpty { line = start }
            else {
                guard let hit = data.range(of: term, in: start..<data.endIndex) else { break }
                line = data[start..<hit.lowerBound].lastIndex(of: 10).map { $0 + 1 } ?? start
            }
            let end = data[line...].firstIndex(of: 10) ?? data.endIndex
            lines.append(String(decoding: data[line..<end], as: UTF8.self))
            start = end + 1
        }
        return lines
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(data: Data, entries: Int) {
        self.data = data
        manifest = RuleSetManifest(bytes: data.count, entries: entries, sha256: Self.digest(data))
    }
}

public extension Configuration {
    var enabledRuleSets: [DirectRuleSet] {
        let ids = Set(activeConnection.ruleSetIDs)
        return ruleSets.filter { ids.contains($0.id) }
    }

    func validateRuleSets() throws {
        guard ruleSets.count <= DirectRuleSet.maximumSets else { throw RuleSetError.limit }
        var ids = Set<UUID>(), names = Set<String>(), sources = Set<String>()
        for set in ruleSets {
            try set.validate()
            guard ids.insert(set.id).inserted, names.insert(set.name.lowercased()).inserted else { throw RuleSetError.duplicate }
            if let source = set.source, !sources.insert(source).inserted { throw RuleSetError.duplicate }
        }
        for line in connections {
            let selection = Set(line.ruleSetIDs)
            guard selection.count == line.ruleSetIDs.count, selection.isSubset(of: ids) else { throw RuleSetError.invalidCache }
            let enabled = ruleSets.filter { selection.contains($0.id) }
            guard enabled.reduce(0, { $0 + $1.count }) <= DirectRuleSet.maximumEntries,
                  enabled.reduce(0, { $0 + $1.bytes }) <= DirectRuleSet.maximumBytes else { throw RuleSetError.limit }
        }
    }

    func linesUsing(_ id: UUID) -> [SavedConnection] { connections.filter { $0.ruleSetIDs.contains(id) } }

    mutating func setRuleSet(_ id: UUID, enabled: Bool) throws {
        guard let index = connections.firstIndex(where: { $0.id == activeProfileID }),
              ruleSets.contains(where: { $0.id == id }) else { throw ConfigurationError.profileChanged }
        var next = self
        next.connections[index].ruleSetIDs.removeAll { $0 == id }
        if enabled { next.connections[index].ruleSetIDs.append(id) }
        try next.validateRuleSets()
        self = next
    }

    mutating func replaceRuleSet(_ set: DirectRuleSet, previous: DirectRuleSet?) throws {
        var next = self
        if let previous {
            guard set.id == previous.id, let index = ruleSets.firstIndex(of: previous) else { throw ConfigurationError.profileChanged }
            next.ruleSets[index] = set
        } else {
            next.ruleSets.append(set)
        }
        try next.validateRuleSets()
        self = next
    }

    mutating func removeRuleSet(_ set: DirectRuleSet) throws {
        guard ruleSets.contains(set) else { throw ConfigurationError.profileChanged }
        guard linesUsing(set.id).isEmpty else { throw RuleSetError.referenced }
        ruleSets.removeAll { $0.id == set.id }
    }
}
