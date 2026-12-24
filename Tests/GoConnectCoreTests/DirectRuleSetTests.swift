import XCTest
@testable import GoConnectCore

final class DirectRuleSetTests: XCTestCase {
    private func fixture() throws -> ConfigurationFile {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GoConnect-SharedRules-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ConfigurationFile(url: root.appendingPathComponent("configuration.json"))
    }

    private func prepare(_ text: String, format: RuleSetFormat = .addresses, name: String = "Sample",
                         source: String? = nil, previous: RuleSetImport? = nil) throws -> RuleSetImport {
        try RuleSetImport(name: name, source: source, format: format, input: Data(text.utf8),
                          previous: previous?.record, oldData: previous?.data)
    }

    func testAddressAndMihomoDomainsHaveDifferentDefaultsAndCanonicalIPRanges() throws {
        let local = try prepare("\u{feff}# 标题\r\nHOST.example.\r*.host.example\n=exact.example\n" +
                                "192.0.2.18\n192.0.2.18/32\n2001:db8::1\n2001:db8::cd/64\n")
        XCTAssertEqual(String(decoding: local.data, as: UTF8.self),
                       "+.host.example\n=exact.example\n192.0.2.18/32\n2001:db8::1/128\n2001:db8::/64\n")
        XCTAssertEqual(local.record.domains, 2)
        XCTAssertEqual(local.record.addresses, 3)
        let remote = try prepare("""
            payload:
              - 'host.example' # 精确
              - "+.host.example"
              - DOMAIN,exact.example,DIRECT
              - DOMAIN-SUFFIX,CN
              - +.xn--fiqs8s
              - IP-CIDR,192.0.2.0/24,DIRECT,no-resolve
              - IP-CIDR6,2001:db8::/32,no-resolve
            """, format: .mihomo)
        XCTAssertEqual(String(decoding: remote.data, as: UTF8.self),
                       "=host.example\n+.host.example\n=exact.example\n+.cn\n+.xn--fiqs8s\n192.0.2.0/24\n2001:db8::/32\n")
        XCTAssertEqual(remote.topLevelSuffixes, ["cn", "xn--fiqs8s"])
        XCTAssertNil(remote.removed)
        XCTAssertEqual(remote.additions, remote.data)
        XCTAssertEqual(try prepare(String(decoding: remote.data, as: UTF8.self)).data, remote.data)
    }

    func testReplacementSearchCoversAllChangesBeyondTheVisiblePreview() throws {
        let shared = "+.stable.example\n"
        let old = try prepare(shared + (0..<2000).map { "old\($0).example\n" }.joined())
        let changed = try prepare((0..<3000).map { "new\($0).example\n" }.joined() + shared + shared, previous: old)
        XCTAssertEqual(changed.record.id, old.record.id)
        XCTAssertEqual(changed.added, 3000)
        XCTAssertEqual(changed.removed, 2000)
        XCTAssertEqual(RuleSetSnapshot.matches(in: changed.data, query: "").count, 12)
        XCTAssertEqual(RuleSetSnapshot.matches(in: changed.additions, query: " NEW2999. "), ["+.new2999.example"])
        XCTAssertEqual(RuleSetSnapshot.matches(in: changed.removals, query: "old1999."), ["+.old1999.example"])
        XCTAssertTrue(RuleSetSnapshot.matches(in: changed.additions, query: "stable").isEmpty)
        XCTAssertTrue(RuleSetSnapshot.matches(in: changed.removals, query: "stable").isEmpty)
        XCTAssertTrue(RuleSetSnapshot.matches(in: changed.data, query: "old").isEmpty)
        let again = try prepare(String(decoding: changed.data, as: UTF8.self), previous: changed)
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(again.removed, 0)
    }

    func testRejectsUnsupportedActionsMalformedContentAndOverLimitWithoutPartialImport() throws {
        for value in ["MATCH,DIRECT", "DOMAIN,ok.example,Proxy", "DOMAIN-SUFFIX,*.example.com,DIRECT",
                      "DOMAIN,192.0.2.3", "DOMAIN,*.x.example", "IP-CIDR6,192.0.2.0/24", "IP-CIDR,2001:db8::/64",
                      "DOMAIN,foo.example,DIRECT,no-resolve", "192.0.2.1\u{0}IGNORE", "0.0.0.0/0", "127.0.0.1",
                      "*.mihomo.example", "+.1", "localhost", "proxies:", "payload:", "192.0.2.0/88",
                      "https://x.example/file", "203.0.113.6:443", "DOMAIN-KEYWORD,news", "RULE-SET,Test,DIRECT",
                      "2001:db8::/0", "::1", "a..example", "IP-CIDR,192.0.2.3", String(repeating: "s", count: 513)] {
            XCTAssertThrowsError(try prepare("valid.example\n# note\n" + value, format: .mihomo)) {
                XCTAssertEqual($0 as? RuleSetError, .invalidLine(3), value)
            }
        }
        for invalid in ["payload:\n  - 'bad.example", "payload:\n  other: value", "payload:\n  - !!binary bG9s",
                        "payload:\n - +.foo.example\nrules:\n - MATCH,DIRECT"] {
            XCTAssertThrowsError(try prepare(invalid, format: .mihomo))
        }
        XCTAssertThrowsError(try prepare("# empty\n// note\n"))
        XCTAssertThrowsError(try prepare("a.example", name: " "))
        XCTAssertThrowsError(try prepare("a.example", name: String(repeating: "字", count: 65)))
        for bytes in [Data([0xff, 0xfe]), Data(repeating: 32, count: DirectRuleSet.maximumBytes + 1)] {
            XCTAssertThrowsError(try RuleSetImport(name: "x", source: nil, format: .addresses, input: bytes))
        }
    }

    func testSourceAndDomesticPresetsRejectPrivateURLsSecretsAndKindConfusion() throws {
        for source in ["http://example.org/list", "https://user:pass@example.org/list", "https://example.org:443/list",
                       "https://example.org:/list", "https://example.org/list?secret=fake", "https://example.org/list#x",
                       "https://example.org", "https://host.local/list", "https://127.0.0.1/list",
                       "https://[::1]/list", "https://localhost/list", "https://a.localhost/path",
                       "https://%65xample.org/list", "https://example.org/path with spaces"] {
            XCTAssertThrowsError(try DirectRuleSet.checkSource(source), source)
        }
        XCTAssertNoThrow(try DirectRuleSet.checkSource("https://Rules.example/list.yaml"))
        for kind in DomesticRuleSet.allCases {
            let valid = kind == .geosite ? "+.cn" : "192.0.2.0/24"
            XCTAssertEqual(try prepare(valid, format: .mihomo, source: kind.source).record.preset, kind)
            XCTAssertThrowsError(try prepare("+.example.org\n192.0.2.0/24", format: .mihomo, source: kind.source))
            XCTAssertThrowsError(try prepare(valid, format: .addresses, source: kind.source))
        }
    }

    func testPrivateSnapshotsVerifyPermissionsDigestAndRejectLinksAndMutation() throws {
        let file = try fixture()
        let item = try prepare("direct.example")
        let cache = file.ruleSetCache
        let manager = FileManager.default
        try cache.store(item.data, for: item.record)
        let path = cache.directory.appendingPathComponent(item.record.digest + ".txt")
        func permissions(_ url: URL) throws -> Int? {
            try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try permissions(cache.directory), 0o700)
        XCTAssertEqual(try permissions(path), 0o600)
        XCTAssertEqual(try cache.read(item.record), item.data)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        XCTAssertThrowsError(try cache.read(item.record))
        try cache.store(item.data, for: item.record)
        var tampered = item.data
        tampered[2] = 97
        try tampered.write(to: path)
        XCTAssertThrowsError(try cache.read(item.record))
        XCTAssertThrowsError(try cache.store(tampered, for: item.record))
        try cache.store(item.data, for: item.record)
        let original = path.appendingPathExtension("original")
        try manager.linkItem(at: path, to: original)
        XCTAssertThrowsError(try cache.read(item.record))
        try manager.removeItem(at: path)
        try manager.createSymbolicLink(at: path, withDestinationURL: original)
        XCTAssertThrowsError(try cache.read(item.record))
        try cache.store(item.data, for: item.record)
        XCTAssertEqual(try Data(contentsOf: original), item.data)
        let second = try prepare("direct.example", name: "same data")
        cache.discard([item.record], keeping: [second.record])
        XCTAssertEqual(try cache.read(second.record), item.data)
        cache.discard([item.record], keeping: [])
        XCTAssertFalse(manager.fileExists(atPath: path.path))
        XCTAssertTrue(manager.fileExists(atPath: original.path))
    }

    func testConfigurationUpgradeOnlyOnOptInKeepsOriginalBackupAndOldMode() throws {
        let file = try fixture()
        var original = Configuration()
        original.routingMode = .global
        original.accessMode = .applicationProxy
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        var lines = try XCTUnwrap(legacy["connections"] as? [[String: Any]])
        lines[0].removeValue(forKey: "ruleSetIDs")
        lines[0].removeValue(forKey: "localProxyOnly")
        legacy["connections"] = lines
        let bytes = try JSONSerialization.data(withJSONObject: legacy)
        try bytes.write(to: file.url)
        var current = try file.load()
        XCTAssertEqual(current, original)
        XCTAssertEqual(current.fileSchemaVersion, 7)
        XCTAssertFalse(current.activeConnection.localProxyOnly)
        XCTAssertEqual(current.activeConnection.routingMode, .global)
        let backup = file.url.deletingPathExtension().appendingPathExtension("v7.backup.json")
        current.connections[0].localProxyOnly = true
        try file.save(current)
        func version() throws -> Int? {
            (try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any])?["schemaVersion"] as? Int
        }
        XCTAssertEqual(try version(), 8)
        XCTAssertEqual(try file.load(), current)
        XCTAssertEqual(try Data(contentsOf: backup), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int, 0o600)
        current.connections[0].localProxyOnly = false
        try file.save(current)
        XCTAssertEqual(try version(), 7)
        let set = try prepare("direct.example").record
        try current.replaceRuleSet(set, previous: nil)
        try file.save(current)
        XCTAssertEqual(try version(), 8)
        XCTAssertEqual(try file.load(), current)
        XCTAssertEqual(try Data(contentsOf: backup), bytes)
        try current.removeRuleSet(set)
        try file.save(current)
        XCTAssertEqual(try version(), 7)
    }

    func testMembershipAndQuotasApplyToAllLinesIncludingNonActiveReferences() throws {
        var configuration = Configuration()
        let item = try prepare("a.example", source: "https://example.org/one").record
        try configuration.replaceRuleSet(item, previous: nil)
        try configuration.setRuleSet(item.id, enabled: true)
        try configuration.add(name: "Second", copyCurrent: true)
        XCTAssertEqual(configuration.linesUsing(item.id).count, 2)
        let copy = configuration
        XCTAssertThrowsError(try configuration.replaceRuleSet(prepare("b.example", name: "SaMPLE").record, previous: nil))
        XCTAssertThrowsError(try configuration.replaceRuleSet(prepare("b.example", name: "new", source: item.source).record, previous: nil))
        XCTAssertThrowsError(try configuration.removeRuleSet(item))
        XCTAssertEqual(configuration, copy)
        for (entries, bytes) in [(DirectRuleSet.maximumEntries, 4_000_000), (100_000, DirectRuleSet.maximumBytes)] {
            let big = DirectRuleSet(id: UUID(), name: "Big", source: nil, format: .addresses, updated: 0,
                                    domains: entries, addresses: 0, bytes: bytes, digest: item.digest)
            var next = configuration
            try next.replaceRuleSet(big, previous: nil)
            XCTAssertThrowsError(try next.setRuleSet(big.id, enabled: true))
            next.connections[0].ruleSetIDs.append(big.id)
            XCTAssertThrowsError(try JSONEncoder().encode(next))
        }
        for id in [item.id, UUID()] {
            var duplicateOrMissing = copy
            duplicateOrMissing.connections[0].ruleSetIDs.append(id)
            XCTAssertThrowsError(try duplicateOrMissing.validateRuleSets())
        }
        for n in 1...DirectRuleSet.maximumSets {
            configuration.ruleSets.append(try prepare("entry\(n).example", name: "Set \(n)").record)
        }
        XCTAssertThrowsError(try configuration.validateRuleSets())
    }
}
