import Foundation
import HanTaskCore
import XCTest

final class CLISymlinkManagerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hantask-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeExecutable(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testInstallCreatesParentDirectoryAndUninstallRemovesLink() throws {
        let dir = try makeTempDir()
        let target = dir.appendingPathComponent("app/hantask")
        let link = dir.appendingPathComponent("nested/bin/hantask")
        try makeExecutable(at: target)

        XCTAssertEqual(CLISymlinkManager.status(linkURL: link, expectedTargetURL: target), .notInstalled)

        try CLISymlinkManager.install(targetURL: target, linkURL: link)
        XCTAssertEqual(
            CLISymlinkManager.status(linkURL: link, expectedTargetURL: target),
            .installed(target: target.standardizedFileURL.path)
        )

        try CLISymlinkManager.uninstall(targetURL: target, linkURL: link)
        XCTAssertEqual(CLISymlinkManager.status(linkURL: link, expectedTargetURL: target), .notInstalled)

        // Idempotent second uninstall.
        try CLISymlinkManager.uninstall(targetURL: target, linkURL: link)
    }

    func testInstallReplacesBrokenOrForeignSymlink() throws {
        let dir = try makeTempDir()
        let target = dir.appendingPathComponent("app/hantask")
        let foreign = dir.appendingPathComponent("nonexistent/old-hantask")
        let link = dir.appendingPathComponent("bin/hantask")
        try makeExecutable(at: target)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: foreign.path)

        XCTAssertEqual(
            CLISymlinkManager.status(linkURL: link, expectedTargetURL: target),
            .pointingElsewhere(currentTarget: foreign.path)
        )

        XCTAssertThrowsError(try CLISymlinkManager.uninstall(targetURL: target, linkURL: link))

        try CLISymlinkManager.install(targetURL: target, linkURL: link)
        XCTAssertEqual(
            CLISymlinkManager.status(linkURL: link, expectedTargetURL: target),
            .installed(target: target.standardizedFileURL.path)
        )
    }

    func testRefusesToOverwriteOrRemoveRegularFile() throws {
        let dir = try makeTempDir()
        let target = dir.appendingPathComponent("app/hantask")
        let link = dir.appendingPathComponent("bin/hantask")
        try makeExecutable(at: target)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("user file".utf8).write(to: link)

        XCTAssertEqual(CLISymlinkManager.status(linkURL: link, expectedTargetURL: target), .occupiedByRegularFile)
        XCTAssertThrowsError(try CLISymlinkManager.install(targetURL: target, linkURL: link))
        XCTAssertThrowsError(try CLISymlinkManager.uninstall(targetURL: target, linkURL: link))
        XCTAssertEqual(try Data(contentsOf: link), Data("user file".utf8))
    }
}
