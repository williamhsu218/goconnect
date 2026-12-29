import Foundation
import Darwin
import GoConnectCore

indirect enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}
struct SubscriptionNode: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var type: String
    var proxy: [String: JSONValue]
    var id: String { name }
}
struct SubscriptionPayload: Codable, Equatable, Sendable {
    var name: String
    var url: String
    var nodes: [SubscriptionNode]
    var updated: Int64
    var userInfo: String
    var unsupportedCount: Int?
    // Keep the last full catalog update independent from a header-only refresh.
    var usageRefreshedAt: Int64?
    var usageTimestamp: Int64 { usageRefreshedAt ?? updated }
}

struct CatalogRefreshSummary: Equatable, Sendable {
    var retainedRemovedNames: [String] = []
    var updatedNodeNames: [String] = []
}

struct Subscription: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var payload: SubscriptionPayload
    private(set) var retainedNodes: [SubscriptionNode]?

    func node(for selection: SubscriptionSelection) -> SubscriptionNode? {
        guard selection.subscriptionID == id else { return nil }
        return payload.nodes.first { $0.name == selection.nodeName } ?? retainedNode(for: selection)
    }

    func retainedNode(for selection: SubscriptionSelection) -> SubscriptionNode? {
        guard selection.subscriptionID == id,
              !payload.nodes.contains(where: { $0.name == selection.nodeName }) else { return nil }
        return retainedNodes?.first { $0.name == selection.nodeName }
    }

    /// Explicit refresh adopts updated parameters for surviving same-named nodes
    /// (active sessions keep their own in-flight snapshot), while retaining
    /// removed nodes so saved lines remain usable until the user switches.
    mutating func replaceCatalog(with updated: SubscriptionPayload, selections: [SubscriptionSelection]) -> CatalogRefreshSummary {
        var seen: Set<String> = []
        var retained: [SubscriptionNode] = []
        var summary = CatalogRefreshSummary()
        for selection in selections where selection.subscriptionID == id {
            guard seen.insert(selection.nodeName).inserted, let previous = node(for: selection) else { continue }
            if let replacement = updated.nodes.first(where: { $0.name == selection.nodeName }) {
                if previous != replacement {
                    summary.updatedNodeNames.append(selection.nodeName)
                }
            } else {
                retained.append(previous)
                summary.retainedRemovedNames.append(selection.nodeName)
            }
        }
        payload = updated
        retainedNodes = retained.isEmpty ? nil : retained
        return summary
    }

    /// Drops retained snapshots that are no longer referenced by any saved line
    /// or have reappeared in the live catalog.
    @discardableResult
    mutating func pruneRetainedNodes(keeping selections: [SubscriptionSelection]) -> Bool {
        guard let existing = retainedNodes, !existing.isEmpty else { return false }
        let activeNames = Set(selections.filter { $0.subscriptionID == id }.map(\.nodeName))
        let catalogNames = Set(payload.nodes.map(\.name))
        let kept = existing.filter { activeNames.contains($0.name) && !catalogNames.contains($0.name) }
        guard kept != existing else { return false }
        retainedNodes = kept.isEmpty ? nil : kept
        return true
    }

    /// Match the running node including its credentials. An address or display
    /// name alone can belong to several unrelated plans on a shared server.
    static func sharedUsageSource(for node: SubscriptionNode?, selected: Subscription?,
                                  in catalog: [Subscription]) -> Subscription? {
        guard let node, let selected else { return nil }
        func matches(_ source: Subscription) -> Bool {
            source.payload.url.hasPrefix("https://") &&
                source.quotaValues["estimated"] == 1 &&
                source.payload.nodes.contains(node) && source.quota != nil
        }
        if matches(selected) { return selected }
        guard selected.payload.url.hasPrefix("local://") else { return nil }
        let sources = catalog.lazy.filter(matches).prefix(2)
        return sources.count == 1 ? sources.first : nil
    }

    mutating func applySharedUsage(_ header: String, at now: Date) -> Bool {
        guard header.utf8.count <= 4096 else { return false }
        var candidate = self
        candidate.payload.userInfo = header
        let values = candidate.quotaValues
        guard values["upload"] != nil, values["download"] != nil,
              let quota = candidate.quota, quota.estimated, quota.warning == nil,
              (values["updated"] ?? 0) >= (quotaValues["updated"] ?? 0) else { return false }
        payload.userInfo = header
        payload.usageRefreshedAt = Int64(now.timeIntervalSince1970)
        return true
    }

    var quotaValues: [String: Int64] {
        var result: [String: Int64] = [:]
        for field in payload.userInfo.split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[pair[0].trimmingCharacters(in: .whitespaces)] = Int64(pair[1].trimmingCharacters(in: .whitespaces)) }
        }
        return result
    }
    var quota: SubscriptionQuota? { SubscriptionQuota(values: quotaValues) }
    var quotaText: String? { quota?.summary }
}

struct SubscriptionQuota: Equatable {
    let total: Int64
    let used: Int64
    let estimated: Bool
    let warning: String?
    let detail: String?

    init?(values: [String: Int64]) {
        guard let total = values["total"], total > 0,
              values["upload"] != nil || values["download"] != nil else { return nil }
        let up = values["upload"] ?? 0, down = values["download"] ?? 0
        guard up >= 0, down >= 0 else { return nil }
        self.total = total
        used = up > Int64.max - down ? Int64.max : up + down
        estimated = values["estimated"] == 1
        warning = values["auth_required"] == 1 ? "授权已过期，显示上次用量" :
            values["stale"] == 1 ? "更新未成功，显示上次用量" : nil
        var parts = [String]()
        if estimated {
            if let start = Self.date(values["since"], beijing: true) { parts.append("\(start) 起算") }
            if let reset = Self.date(values["reset"], beijing: true) { parts.append("\(reset) 重置") }
            if !parts.isEmpty { parts.append("北京时间") }
        } else {
            if let updated = Self.date(values["updated"]) { parts.append("用量更新于 \(updated)") }
            if let expiry = Self.date(values["expire"]) { parts.append("\(expiry) 到期") }
        }
        detail = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var remaining: Int64 { max(0, total - used) }
    var fraction: Double { min(1, Double(used) / Double(total)) }
    var remainingText: String { "剩余 \(Self.amount(remaining))" }
    var usedText: String { "已用 \(Self.amount(used)) / \(Self.amount(total))" }
    var summary: String {
        [warning, estimated ? "整机共享估算" : nil, remainingText, usedText, detail]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private static func amount(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 GiB" }
        if bytes < 10_737_419 { return "<0.01 GiB" }
        let value = Double(bytes) / 1_073_741_824
        return String(format: bytes.isMultiple(of: 1_073_741_824) ? "%.0f GiB" : "%.2f GiB", value)
    }

    private static func date(_ epoch: Int64?, beijing: Bool = false) -> String? {
        guard let epoch, (1..<253_402_300_800).contains(epoch) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        if beijing { formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600) }
        formatter.dateFormat = beijing ? "M月d日 HH:mm" : "yyyy年M月d日 HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: Double(epoch)))
    }
}

struct SubscriptionLibrary {
    let url: URL
    func load() throws -> [Subscription] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([Subscription].self, from: Data(contentsOf: url))
    }
    func save(_ items: [Subscription]) throws {
        let data = try JSONEncoder().encode(items)
        let directory = url.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = directory.appendingPathComponent(".subscriptions-" + UUID().uuidString)
        guard manager.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(at: staging) }
        try data.write(to: staging)
        guard rename(staging.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    static func request(runtime: URL, importing: Bool, url: String = "", fileContent: String? = nil, name: String = "") async throws -> [SubscriptionPayload] {
        try await Task.detached {
            let p = Process(), input = Pipe(), output = Pipe()
            p.executableURL = runtime.appendingPathComponent("bin/GoConnectTransport")
            p.arguments = [fileContent != nil ? "subscription-file" : importing ? "subscription-import" : "subscription-fetch"]
            p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
            p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
            try p.run()
            if let fileContent { try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(["content": fileContent, "name": name])) }
            else if !importing { try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(["url": url])) }
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                let event = try? JSONDecoder().decode(TransportEvent.self, from: data)
                throw NSError(domain: "Subscription", code: 1, userInfo: [NSLocalizedDescriptionKey: event?.message ?? "无法读取订阅，已保留现有内容。"])
            }
            return try JSONDecoder().decode([SubscriptionPayload].self, from: data)
        }.value
    }
}
