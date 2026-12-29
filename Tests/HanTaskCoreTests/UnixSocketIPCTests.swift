import Foundation
import HanTaskCore
import XCTest

final class UnixSocketIPCTests: XCTestCase {
    func testRoundTripPingAndMissingSocketError() throws {
        let dir = URL(fileURLWithPath: "/tmp/ht-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketURL = dir.appendingPathComponent("d.sock")
        let client = UnixSocketClient(socketURL: socketURL)

        XCTAssertThrowsError(try client.send(.ping)) { error in
            guard let htError = error as? HanTaskError else {
                return XCTFail("Unexpected error: \(error)")
            }
            if case .daemonNotRunning = htError {
                return
            }
            XCTFail("Expected daemonNotRunning, got \(htError)")
        }

        let server = UnixSocketServer(socketURL: socketURL)
        try server.start { request in
            switch request {
            case .ping:
                return .success(message: "pong-ok")
            default:
                return .failure("unsupported")
            }
        }
        defer { server.stop() }

        let response = try client.send(.ping)
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.message, "pong-ok")
    }
}
