import Foundation

/// Parse a data-only subset, never a full Clash configuration. The same
/// canonical byte stream is reviewed, saved, checksummed and passed to Go.
public struct RuleSetImport: Identifiable, Sendable {
    public let id = UUID()
    public let record: DirectRuleSet
    public let previous: DirectRuleSet?
    public let data: Data
    public let topLevelSuffixes: [String]
    public let added: Int
    public let removed: Int?
    public let additions: Data
    public let removals: Data

    public init(name: String, source: String?, format: RuleSetFormat, input: Data,
                previous: DirectRuleSet? = nil, oldData: Data? = nil) throws {
        guard input.count <= DirectRuleSet.maximumBytes else { throw RuleSetError.limit }
        if let source { try DirectRuleSet.checkSource(source) }
        guard var text = String(data: input, encoding: .utf8) else { throw RuleSetError.invalidLine(1) }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var data = Data(), seen = Set<String>(), additions = Data(), broad: [String] = []
        var domains = 0, addresses = 0, newCount = 0
        var payload = false
        var old = Set(oldData.map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) } ?? [])
        try lines.enumerateLinesWithIndex { raw, number in
            if number % 256 == 0 { try Task.checkCancellation() }
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { return }
            if let marker = line.range(of: " #") { line = String(line[..<marker.lowerBound]).trimmingCharacters(in: .whitespaces) }
            if line == "payload:" && !payload && seen.isEmpty && format == .mihomo { payload = true; return }
            if payload {
                guard line.hasPrefix("- ") else { throw RuleSetError.invalidLine(number) }
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if let quote = line.first, quote == "'" || quote == "\"" {
                    guard line.count > 2, line.last == quote else { throw RuleSetError.invalidLine(number) }
                    line = String(line.dropFirst().dropLast())
                }
            }
            guard line.utf8.count <= 512, line.utf8.allSatisfy({ $0 >= 32 && $0 <= 126 }),
                  let value = Self.normalized(line, format: format) else {
                throw RuleSetError.invalidLine(number)
            }
            guard seen.insert(value).inserted else { return }
            if value.hasPrefix("+.") || value.first == "=" {
                domains += 1
                if value.hasPrefix("+."), !value.dropFirst(2).contains(".") { broad.append(String(value.dropFirst(2))) }
            } else { addresses += 1 }
            if old.remove(value) == nil {
                newCount += 1
                if oldData != nil {
                    additions.append(contentsOf: value.utf8)
                    additions.append(10)
                }
            }
            data.append(contentsOf: value.utf8)
            data.append(10)
            guard seen.count <= DirectRuleSet.maximumEntries, data.count <= DirectRuleSet.maximumBytes else {
                throw RuleSetError.limit
            }
        }
        guard !seen.isEmpty else { throw RuleSetError.empty }
        let record = DirectRuleSet(id: previous?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                  source: source, format: format, updated: Int64(Date().timeIntervalSince1970),
                                  domains: domains, addresses: addresses, bytes: data.count, digest: RuleSetSnapshot.digest(data))
        try record.validate()
        self.record = record
        self.previous = previous
        self.data = data
        topLevelSuffixes = broad.sorted()
        added = newCount
        removed = oldData == nil ? nil : old.count
        self.additions = oldData == nil ? data : additions
        var removals = Data()
        for value in old.sorted() {
            removals.append(contentsOf: value.utf8)
            removals.append(10)
        }
        self.removals = removals
    }

    private static func normalized(_ raw: String, format: RuleSetFormat) -> String? {
        var address = raw
        var suffix = format == .addresses
        var kind: String?
        if raw.contains(",") {
            let fields = raw.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard (2...4).contains(fields.count), ["DOMAIN", "DOMAIN-SUFFIX", "IP-CIDR", "IP-CIDR6"].contains(fields[0]) else { return nil }
            kind = fields[0]
            address = fields[1]
            suffix = kind == "DOMAIN-SUFFIX"
            var rest = fields.dropFirst(2)
            if rest.first == "DIRECT" { rest = rest.dropFirst() }
            if kind == "IP-CIDR" || kind == "IP-CIDR6", rest.first == "no-resolve" { rest = rest.dropFirst() }
            guard rest.isEmpty, !address.hasPrefix("*."), !address.hasPrefix("+.") else { return nil }
        } else if address.hasPrefix("+.") || (format == .addresses && address.hasPrefix("*.")) {
            suffix = true
            kind = "DOMAIN-SUFFIX"
            address.removeFirst(2)
        } else if address.first == "=" {
            suffix = false
            kind = "DOMAIN"
            address.removeFirst()
        }
        if kind == "DOMAIN-SUFFIX" && !address.contains(".") {
            let tld = address.lowercased()
            guard (2...63).contains(tld.utf8.count),
                  tld.utf8.allSatisfy({ (97...122).contains($0) }) ||
                  (tld.hasPrefix("xn--") && (try? DomainRule("x." + tld)) != nil) else { return nil }
            return "+." + tld
        }
        if address.contains(":") || address.contains("/") || address.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            guard let canonical = DirectAddress.canonical(address), kind == nil || kind == "IP-CIDR" || kind == "IP-CIDR6" else { return nil }
            if let kind {
                guard canonical.contains("/"), (kind == "IP-CIDR6") == canonical.contains(":") else { return nil }
            }
            return canonical.contains("/") ? canonical : canonical + (canonical.contains(":") ? "/128" : "/32")
        }
        guard kind != "IP-CIDR", kind != "IP-CIDR6", !address.hasPrefix("*."),
              let rule = try? DomainRule(address, includeSubdomains: suffix), !rule.isAddress else { return nil }
        return (suffix ? "+." : "=") + rule.domain
    }
}

private extension String {
    // Avoid allocating an array of up to several million blank input lines.
    func enumerateLinesWithIndex(_ body: (Substring, Int) throws -> Void) rethrows {
        var line = 1, rest = self[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: "\n") ?? rest.endIndex
            try body(rest[..<end], line)
            if end == rest.endIndex { break }
            rest = rest[rest.index(after: end)...]
            line += 1
        }
    }
}
