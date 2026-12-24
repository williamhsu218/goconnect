import Foundation
import Darwin
import GoConnectCore

/// The ordinary, unprivileged transport owns the bounded download. No remote
/// URL is passed to the network service, the shell or a process argument.
enum RuleSetSource {
    static func fetch(_ url: String, runtime: URL) async throws -> Data {
        try DirectRuleSet.checkSource(url)
        let process = Process()
        let task = Task.detached(priority: .userInitiated) { () throws -> Data in
            let input = Pipe(), output = Pipe()
            process.executableURL = runtime.appendingPathComponent("bin/GoConnectTransport")
            process.arguments = ["rule-set-fetch"]
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let request = try JSONEncoder().encode(["url": url])
            try Task.checkCancellation()
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw RuleSetError.unavailable
            }
            try process.run()
            defer {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }
            try Task.checkCancellation()
            try input.fileHandleForWriting.write(contentsOf: request)
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try Task.checkCancellation()
            guard process.terminationStatus == 0, !data.isEmpty, data.count <= DirectRuleSet.maximumBytes else {
                throw RuleSetError.unavailable
            }
            return data
        }
        return try await withTaskCancellationHandler {
            do { return try await task.value }
            catch {
                try Task.checkCancellation()
                throw RuleSetError.unavailable
            }
        } onCancel: {
            task.cancel()
            if process.isRunning { process.terminate() }
        }
    }

    static func prepare(name: String, source: String?, format: RuleSetFormat, text: String,
                        previous: DirectRuleSet?, cache: RuleSetCache, runtime: URL) async throws -> RuleSetImport {
        let bytes: Data
        if let source {
            bytes = try await fetch(source, runtime: runtime)
        } else {
            guard text.utf8.count <= DirectRuleSet.maximumBytes else { throw RuleSetError.limit }
            bytes = Data(text.utf8)
        }
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            let old = previous.flatMap { try? cache.read($0) }
            return try RuleSetImport(name: name, source: source, format: format, input: bytes,
                                     previous: previous, oldData: old)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
