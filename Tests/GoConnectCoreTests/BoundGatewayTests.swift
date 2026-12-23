import XCTest
@testable import GoConnectCore

final class BoundGatewayTests: XCTestCase {
    func testNodeScopeRoundTripAndLegacyEvents() throws {
        let json = #"{"event":"ready","gateway":"203.0.113.12","boundGateway":{"interface":"en2","port":12345}}"#
        let event = try JSONDecoder().decode(TransportEvent.self, from: Data(json.utf8))
        var session = RouteSession(ownerPID: 10, controlDirectory: "/tmp", token: "example",
                                   socksPort: 9090, appPaths: [], gateway: try XCTUnwrap(event.gateway))
        session.boundGateway = event.boundGateway
        let data = try JSONEncoder().encode(session)
        let scope = try JSONDecoder().decode(RouteSession.self, from: data).boundGateway
        XCTAssertEqual(scope?.interface, "en2")
        XCTAssertEqual(scope?.port, 12345)
        XCTAssertNil(try JSONDecoder().decode(TransportEvent.self, from: Data(#"{"event":"ready"}"#.utf8)).boundGateway)
        session.boundGateway = nil
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(session), as: UTF8.self).contains("boundGateway"))
    }
}
