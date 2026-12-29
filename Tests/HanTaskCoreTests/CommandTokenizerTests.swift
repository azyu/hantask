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

    func testFormatRoundTrip() throws {
        let cases: [[String]] = [
            ["/opt/homebrew/bin/macmon", "serve", "--host", "127.0.0.1"],
            ["/bin/sh", "-c", "while true; do date; sleep 2; done"],
            ["python3", "my script.py", "--label=it's ok"],
        ]
        for tokens in cases {
            let formatted = CommandTokenizer.format(tokens)
            let reparsed = try CommandTokenizer.tokenize(formatted)
            XCTAssertEqual(reparsed, tokens, "Failed round-trip for \(formatted)")
        }
    }
}
