import Foundation
import XCTest

/// Check launch separately from the operation under test. On macOS the
/// first execution of a newly created script can take several seconds.
/// This branch runs before any session, lease or test marker is touched.
enum TransportFixture {
    static func install(_ script: String, at executable: URL) throws {
        let header = """
        #!/bin/sh
        if [ "$1" = fixture-ready ]; then printf '%s\\n' 'fixture-ready'; exit 0; fi
        """
        try (header + "\n" + script).write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["fixture-ready"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let data = try XCTUnwrap(try output.fileHandleForReading.readToEnd())
        XCTAssertEqual(data, Data("fixture-ready\n".utf8))
    }
}
