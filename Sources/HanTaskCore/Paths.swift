import Darwin
import Foundation

public struct HanTaskPaths: Sendable, Equatable {
    public let homeDirectoryURL: URL

    public var databaseURL: URL {
        homeDirectoryURL.appendingPathComponent("hantask.sqlite3")
    }

    public var socketURL: URL {
        homeDirectoryURL.appendingPathComponent("hantaskd.sock")
    }

    public var daemonLockURL: URL {
        homeDirectoryURL.appendingPathComponent("hantaskd.lock")
    }

    public var guiLockURL: URL {
        homeDirectoryURL.appendingPathComponent("hantask-gui.lock")
    }

    public var logsDirectoryURL: URL {
        homeDirectoryURL.appendingPathComponent("logs", isDirectory: true)
    }

    public init(homeDirectory: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let homeDirectory {
            self.homeDirectoryURL = homeDirectory.standardizedFileURL
        } else if let envHome = environment["HANTASK_HOME"], !envHome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (envHome as NSString).expandingTildeInPath
            self.homeDirectoryURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        } else {
            let appSupport = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/HanTask", isDirectory: true)
            self.homeDirectoryURL = appSupport.standardizedFileURL
        }
    }

    public func logFileURL(forJobName name: String) throws -> URL {
        try Self.validateJobName(name)
        return logsDirectoryURL.appendingPathComponent("\(name).log")
    }

    public func ensureDirectoriesExist() throws {
        for url in [homeDirectoryURL, logsDirectoryURL] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            guard Darwin.chmod(url.path, 0o700) == 0 else {
                throw HanTaskError.ipcError("디렉터리 권한 설정 실패(\(url.path)): \(String(cString: strerror(errno)))")
            }
        }
    }

    public static func validateJobName(_ name: String) throws {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= 64 else {
            throw HanTaskError.invalidJobName(name)
        }
        func isASCIIAlphaNum(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        guard isASCIIAlphaNum(bytes[0]) else {
            throw HanTaskError.invalidJobName(name)
        }
        for b in bytes.dropFirst() {
            let valid = isASCIIAlphaNum(b) || b == 0x2E || b == 0x5F || b == 0x2D // . _ -
            if !valid {
                throw HanTaskError.invalidJobName(name)
            }
        }
    }
}
