import HanTaskCore
import XCTest

final class CommandTokenizerTests: XCTestCase {
    func testPlainAndQuotedTokens() throws {
        XCTAssertEqual(try CommandTokenizer.tokenize("/bin/echo hello world"), ["/bin/echo", "hello", "world"])
        XCTAssertEqual(
            try CommandTokenizer.tokenize("/bin/sh -c 'echo hello; exit 0'"),
            ["/bin/sh", "-c", "echo hello; exit 0"]
        )
        XCTAssertEqual(
            try CommandTokenizer.tokenize("python3 \"my script.py\" --flag=\"a b\""),
            ["python3", "my script.py", "--flag=a b"]
        )
        XCTAssertEqual(
            try CommandTokenizer.tokenize("/bin/echo hello\\ world"),
            ["/bin/echo", "hello world"]
        )
    }

    func testUnterminatedQuotesThrow() {
        XCTAssertThrowsError(try CommandTokenizer.tokenize("/bin/sh -c 'unclosed"))
        XCTAssertThrowsError(try CommandTokenizer.tokenize("/bin/echo \"unclosed"))
        XCTAssertThrowsError(try CommandTokenizer.tokenize("/bin/echo trailing\\"))
    }
}
