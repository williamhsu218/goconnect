import XCTest
import GoConnectCore
@testable import GoConnect

@MainActor
final class NodeLatencyTesterTests: XCTestCase {
    /// Real curl, synthetic helper. Reject both SOCKS requests at loopback,
    /// without opening any outbound connection or resolving a hostname.
    func testCurlUsesAuthenticatedLocalProxyForBothSitesAndRechecksInterface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GoConnect-probe-" + UUID().uuidString)
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = root.appendingPathComponent("fixture.py")
        let output = root.appendingPathComponent("targets")
        let script = #"""
        import json, socket, sys
        req = json.loads(sys.stdin.readline())
        assert req['testInterface'] == 'fixture0'
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            listener.settimeout(8)
            print(json.dumps({'event':'ready','port':listener.getsockname()[1]}), flush=True)
            for _ in range(2):
                with listener.accept()[0] as peer:
                    peer.settimeout(5)
                    with peer.makefile('rb') as wire:
                        def size(): return wire.read(1)[0]
                        assert size() == 5 and 2 in wire.read(size())
                        peer.sendall(bytes([5,2]))
                        assert size() == 1 and wire.read(size()) == b'goconnect'
                        assert wire.read(size()).decode() == req['token']
                        peer.sendall(bytes([1,0]))
                        assert wire.read(4) == bytes([5,1,0,3])
                        name = wire.read(size()).decode()
                        assert wire.read(2) == bytes([1,187])
                        with open(sys.argv[1], 'a') as log: print(name, file=log)
                        peer.sendall(bytes([5,5,0,1,0,0,0,0,0,0]))
            sys.stdin.read()
        """#
        try script.write(to: server, atomically: true, encoding: .utf8)
        let helper = """
        case "$1" in
        recovery-path)
            interface=fixture0
            if test -f \(ShellQuote.argument(output.path)) && test -f \(ShellQuote.argument(root.appendingPathComponent("change").path)); then interface=fixture1; fi
            echo "{\\"interface\\":\\"$interface\\",\\"gateway\\":\\"192.0.2.1\\"}" ;;
        subscription-session) exec /usr/bin/python3 -u \(ShellQuote.argument(server.path)) \(ShellQuote.argument(output.path)) ;;
        *) exit 1 ;;
        esac
        """
        try TransportFixture.install(helper, at: bin.appendingPathComponent("GoConnectTransport"))
        let tester = NodeLatencyTester()
        let node = SubscriptionNode(name: "test", type: "vless", proxy: [:])
        for changed in [false, true] {
            if changed { try Data().write(to: root.appendingPathComponent("change")) }
            let result = await tester.measure(node, runtime: root)
            XCTAssertEqual(result.outcome, changed ? .unmeasured : .unavailable)
            XCTAssertEqual(result.physicalInterface, changed ? nil : "fixture0")
            XCTAssertNil(result.independentMilliseconds)
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "www.gstatic.com\ncp.cloudflare.com\n")
            try FileManager.default.removeItem(at: output)
        }
    }

    func testFirstSuccessStopsAndSecondSuccessIsOneMeasurement() async throws {
        for exit: Int32 in [0, 28, 60, 97] {
            var targets: [NodeLatencyTester.Target] = []
            var result = try await NodeLatencyTester.measureTargets { target in
                targets.append(target)
                return .parse(curlExitCode: target == .google ? exit : 0, output: "204 0.125")
            }
            XCTAssertEqual(targets, exit == 0 ? [.google] : [.google, .cloudflare])
            XCTAssertEqual(result.milliseconds, 125)
            XCTAssertNil(result.independentMilliseconds)
            XCTAssertEqual(result.detail != nil, exit != 0)
            result.physicalInterface = "fixture"
            XCTAssertEqual(result.recordingHistory(after: nil).recentSuccesses, [true])
        }
    }

    func testBothTargetsMustNotAcceptRedirectsOrTreatTLSFailuresAsSuccess() async throws {
        for exit: Int32 in [0, 28, 60, 97] {
            var attempts = 0
            let result = try await NodeLatencyTester.measureTargets { _ in
                attempts += 1
                return .parse(curlExitCode: exit, output: "302 0.135")
            }
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(result.outcome, exit == 28 ? .timeout : .unavailable)
            XCTAssertNil(result.milliseconds)
            XCTAssertNotNil(result.detail)
        }
    }

    func testLocalFailureAndCancellationNeverTryAnotherTarget() async throws {
        for outcome in [NodeLatencyResult.Outcome.unmeasured, .cancelled] {
            let result = try await NodeLatencyTester.measureTargets { target in
                XCTAssertEqual(target, .google)
                return NodeLatencyResult(outcome: outcome)
            }
            XCTAssertEqual(result.outcome, outcome)
        }
        let task = Task { @MainActor in
            try await NodeLatencyTester.measureTargets { target in
                XCTAssertEqual(target, .google)
                withUnsafeCurrentTask { $0?.cancel() }
                return NodeLatencyResult(outcome: .timeout)
            }
        }
        do { _ = try await task.value; XCTFail("cancellation ignored") }
        catch is CancellationError {}
    }
}
