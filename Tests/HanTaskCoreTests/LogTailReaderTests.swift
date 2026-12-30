import Foundation
import HanTaskCore
import XCTest

final class LogTailReaderTests: XCTestCase {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    func testMissingAndEmptyFiles() throws {
        XCTAssertEqual(LogTailReader.readTail(at: url), .missing)
        try Data().write(to: url)
        XCTAssertEqual(LogTailReader.readTail(at: url), .empty)
    }

    func testChunkedTailDropsPartialLeadingLineAndRespectsMaxLines() throws {
        let tail = "one\ntwo\nthree\nfour\nfive"
        let text = String(repeating: "x", count: 320_000) + "\nzero\n" + tail + "\n"
        try Data(text.utf8).write(to: url)
        XCTAssertEqual(LogTailReader.readTail(at: url, maxLines: 5, maxBytes: 4096), .content(tail, truncated: true))
        XCTAssertEqual(LogTailReader.readTail(at: url, maxBytes: 4096), .content("zero\n" + tail, truncated: true))
        XCTAssertEqual(LogTailReader.readTail(at: url, maxLines: 0), .content("", truncated: true))
    }

    func testInvalidUTF8BytesAreDecodedLossily() throws {
        try Data([0xFF, 0xFE, 0x61]).write(to: url)
        XCTAssertEqual(LogTailReader.readTail(at: url), .content("��a", truncated: false))
    }
}
