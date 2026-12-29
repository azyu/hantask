import Foundation
import HanTaskCore
import XCTest

final class SingleInstanceLockTests: XCTestCase {
    func testAcquireBlocksSecondInstanceAndReleasesOnDrop() throws {
        let dir = URL(fileURLWithPath: "/tmp/ht-lock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockURL = dir.appendingPathComponent("gui.lock")

        let first = try SingleInstanceLock.tryAcquire(at: lockURL)
        XCTAssertNotNil(first)

        let second = try SingleInstanceLock.tryAcquire(at: lockURL)
        XCTAssertNil(second)

        first?.release()

        let third = try SingleInstanceLock.tryAcquire(at: lockURL)
        XCTAssertNotNil(third)
        third?.release()
    }
}
