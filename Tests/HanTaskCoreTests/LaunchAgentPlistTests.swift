import Foundation
import HanTaskCore
import XCTest

final class LaunchAgentPlistTests: XCTestCase {
    func testRenderXMLRoundTrip() throws {
        let config = LaunchAgentConfig(
            label: "io.github.azyu.HanTask",
            daemonExecutablePath: "/Applications/HanTask.app/Contents/MacOS/hantaskd",
            homeDirectory: "/tmp/hantask-test-home",
            standardOutPath: "/tmp/hantask-test-home/logs/hantaskd.stdout.log",
            standardErrorPath: "/tmp/hantask-test-home/logs/hantaskd.stderr.log"
        )
        let xml = try config.renderXML()
        let data = try XCTUnwrap(xml.data(using: .utf8))
        let parsed = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        XCTAssertEqual(parsed["Label"] as? String, "io.github.azyu.HanTask")
        XCTAssertEqual(parsed["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(parsed["KeepAlive"] as? Bool, true)
        XCTAssertEqual(parsed["ProcessType"] as? String, "Background")
        XCTAssertEqual(
            parsed["ProgramArguments"] as? [String],
            ["/Applications/HanTask.app/Contents/MacOS/hantaskd", "--home", "/tmp/hantask-test-home"]
        )
    }

    func testRenderXMLWithoutHomeOmitsHomeFlag() throws {
        let config = LaunchAgentConfig(
            daemonExecutablePath: "/Applications/HanTask.app/Contents/MacOS/hantaskd",
            standardOutPath: "/tmp/out.log",
            standardErrorPath: "/tmp/err.log"
        )
        let xml = try config.renderXML()
        let data = try XCTUnwrap(xml.data(using: .utf8))
        let parsed = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(
            parsed["ProgramArguments"] as? [String],
            ["/Applications/HanTask.app/Contents/MacOS/hantaskd"]
        )
    }
}
