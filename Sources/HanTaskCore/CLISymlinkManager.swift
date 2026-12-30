import Darwin
import Foundation

public enum CLISymlinkStatus: Equatable, Sendable {
    case installed(target: String)
    case notInstalled
    case pointingElsewhere(currentTarget: String)
    case occupiedByRegularFile
}

public enum CLISymlinkManager {
    public static var defaultLinkURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/hantask")
    }

    public static func status(
        linkURL: URL = defaultLinkURL,
        expectedTargetURL: URL
    ) -> CLISymlinkStatus {
        var st = stat()
        guard Darwin.lstat(linkURL.path, &st) == 0 else {
            return .notInstalled
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            return .occupiedByRegularFile
        }
        guard let rawDestination = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path) else {
            return .pointingElsewhere(currentTarget: "")
        }
        let resolvedDestination = resolveSymlinkDestination(rawDestination, relativeTo: linkURL)
        let expectedPath = expectedTargetURL.standardizedFileURL.path
        if resolvedDestination == expectedPath {
            return .installed(target: resolvedDestination)
        }
        return .pointingElsewhere(currentTarget: rawDestination)
    }

    public static func install(
        targetURL: URL,
        linkURL: URL = defaultLinkURL
    ) throws {
        let fm = FileManager.default
        let standardizedTarget = targetURL.standardizedFileURL.path
        guard fm.isExecutableFile(atPath: standardizedTarget) else {
            throw HanTaskError.ipcError("hantask 실행 파일을 찾을 수 없습니다: \(standardizedTarget)")
        }

        let parentDir = linkURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var st = stat()
        if Darwin.lstat(linkURL.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFLNK else {
                throw HanTaskError.ipcError("심볼릭 링크 위치에 일반 파일이 이미 존재합니다: \(linkURL.path)")
            }
            try fm.removeItem(at: linkURL)
        }

        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: standardizedTarget)
    }

    public static func uninstall(
        targetURL: URL,
        linkURL: URL = defaultLinkURL
    ) throws {
        switch status(linkURL: linkURL, expectedTargetURL: targetURL) {
        case .notInstalled:
            return
        case .installed:
            try FileManager.default.removeItem(at: linkURL)
        case .pointingElsewhere(let current):
            throw HanTaskError.ipcError("다른 대상을 가리키는 심볼릭 링크는 해제하지 않습니다: \(current)")
        case .occupiedByRegularFile:
            throw HanTaskError.ipcError("심볼릭 링크가 아닌 파일은 삭제하지 않습니다: \(linkURL.path)")
        }
    }

    private static func resolveSymlinkDestination(_ rawDestination: String, relativeTo linkURL: URL) -> String {
        if rawDestination.hasPrefix("/") {
            return URL(fileURLWithPath: rawDestination).standardizedFileURL.path
        }
        return linkURL.deletingLastPathComponent()
            .appendingPathComponent(rawDestination)
            .standardizedFileURL.path
    }
}
