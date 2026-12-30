import Darwin
import Foundation
import HanTaskCore
import XCTest

final class UnixSocketIPCTests: XCTestCase {
    func testRoundTripPingAndMissingSocketError() throws {
        let socketURL = try makeSocketURL()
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

    private func makeSocketURL() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/ht-ipc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("d.sock")
    }

    func testSecondServerFailureDoesNotUnlinkRunningServerSocket() throws {
        let socketURL = try makeSocketURL()
        let server1 = UnixSocketServer(socketURL: socketURL)
        try server1.start { _ in .success(message: "pong") }
        defer { server1.stop() }
        do {
            let server2 = UnixSocketServer(socketURL: socketURL)
            XCTAssertThrowsError(try server2.start { _ in .failure("unexpected") }) { error in
                guard case HanTaskError.daemonAlreadyRunning = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))
        XCTAssertEqual(try UnixSocketClient(socketURL: socketURL).send(.ping).message, "pong")
    }

    func testStartRefusesToUnlinkNonSocketFile() throws {
        let socketURL = try makeSocketURL()
        try Data("keep-me".utf8).write(to: socketURL)
        let server = UnixSocketServer(socketURL: socketURL)
        defer { server.stop() }
        XCTAssertThrowsError(try server.start { _ in .failure("unexpected") }) { error in
            guard case HanTaskError.ipcError = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))
        XCTAssertEqual(try String(contentsOf: socketURL, encoding: .utf8), "keep-me")
    }

    func testSlowClientTimesOutWithoutBlockingOtherClients() throws {
        let socketURL = try makeSocketURL()
        let server = UnixSocketServer(socketURL: socketURL, ioTimeout: 0.4)
        try server.start { _ in .success(message: "pong") }
        defer { server.stop() }

        let slowFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard slowFD >= 0 else { return XCTFail("socket: \(errno)") }
        defer { Darwin.close(slowFD) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(slowFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            return XCTFail("setsockopt: \(errno)")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketURL.path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return XCTFail("Path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            bytes.withUnsafeBytes { dest.copyBytes(from: $0) }
        }
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(slowFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { return XCTFail("connect: \(errno)") }

        let client = UnixSocketClient(socketURL: socketURL, receiveTimeout: 0.3, sendTimeout: 0.3)
        XCTAssertEqual(try client.send(.ping).message, "pong")

        // Drain the timeout error response and verify that the server closed the connection.
        var buffer = [UInt8](repeating: 0, count: 1024)
        var count: Int
        repeat {
            count = Darwin.read(slowFD, &buffer, buffer.count)
        } while count > 0 || (count < 0 && errno == EINTR)
        XCTAssertTrue(count == 0 || (count < 0 && errno == ECONNRESET))
    }
}
