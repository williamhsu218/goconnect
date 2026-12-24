import Darwin
import Foundation

/// A content-addressed cache keeps the last confirmed snapshot intact until
/// the single atomic configuration save changes its reference.
public struct RuleSetCache: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    private func path(_ record: DirectRuleSet) throws -> URL {
        try record.validate()
        let values = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard values[.type] as? FileAttributeType == .typeDirectory,
              (values[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let mode = (values[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 == 0 else { throw RuleSetError.invalidCache }
        return directory.appendingPathComponent(record.digest + ".txt")
    }

    public func read(_ record: DirectRuleSet) throws -> Data {
        do {
            let url = try path(record)
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw RuleSetError.invalidCache }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size == record.bytes,
                  let data = try file.read(upToCount: record.bytes + 1), data.count == record.bytes,
                  RuleSetSnapshot.digest(data) == record.digest, data.last == 10,
                  data.withUnsafeBytes({ raw in
                      var count = 0
                      for byte in raw.bindMemory(to: UInt8.self) where byte == 10 { count += 1 }
                      return count
                  }) == record.count else { throw RuleSetError.invalidCache }
            return data
        } catch { throw RuleSetError.invalidCache }
    }

    public func store(_ data: Data, for record: DirectRuleSet) throws {
        try record.validate()
        guard data.count == record.bytes, RuleSetSnapshot.digest(data) == record.digest else { throw RuleSetError.invalidCache }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = try path(record)
        if (try? read(record)) == data { return }
        let temp = directory.appendingPathComponent(".pending-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); try? manager.removeItem(at: temp) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        _ = try read(record)
    }

    public func snapshot(for configuration: Configuration) throws -> RuleSetSnapshot? {
        try configuration.validateRuleSets()
        let enabled = configuration.enabledRuleSets
        guard !enabled.isEmpty else { return nil }
        var data = Data(), entries = 0
        for set in enabled {
            data.append(try read(set))
            entries += set.count
        }
        return RuleSetSnapshot(data: data, entries: entries)
    }

    /// Only consider known replaced snapshots. Never scan or prune the
    /// directory, and keep any digest referenced by a live draft or profile.
    public func discard(_ records: [DirectRuleSet], keeping: [DirectRuleSet]) {
        let keep = Set(keeping.map(\.digest))
        for record in records where !keep.contains(record.digest) {
            guard let path = try? path(record), (try? read(record)) != nil else { continue }
            try? FileManager.default.removeItem(at: path)
        }
    }
}

public extension ConfigurationFile {
    var ruleSetCache: RuleSetCache {
        RuleSetCache(directory: url.deletingLastPathComponent().appendingPathComponent("DirectRuleSets"))
    }
}
