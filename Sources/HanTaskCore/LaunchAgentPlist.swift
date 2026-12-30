import Foundation

public struct LaunchAgentConfig: Sendable, Equatable {
    public let label: String
    public let daemonExecutablePath: String
    public let homeDirectory: String?
    public let standardOutPath: String
    public let standardErrorPath: String
    public let runAtLoad: Bool
    public let keepAlive: Bool
    public let keepAliveOnCrashOnly: Bool

    public init(
        label: String = "io.github.azyu.HanTask",
        daemonExecutablePath: String,
        homeDirectory: String? = nil,
        standardOutPath: String,
        standardErrorPath: String,
        runAtLoad: Bool = true,
        keepAlive: Bool = true,
        keepAliveOnCrashOnly: Bool = true
    ) {
        self.label = label
        self.daemonExecutablePath = daemonExecutablePath
        self.homeDirectory = homeDirectory
        self.standardOutPath = standardOutPath
        self.standardErrorPath = standardErrorPath
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.keepAliveOnCrashOnly = keepAliveOnCrashOnly
    }

    public static func defaultInstallURL(label: String = "io.github.azyu.HanTask") -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public func renderXML() throws -> String {
        var programArguments = [daemonExecutablePath]
        if let homeDirectory, !homeDirectory.isEmpty {
            programArguments.append(contentsOf: ["--home", homeDirectory])
        }

        let keepAliveValue: Any = keepAlive && keepAliveOnCrashOnly ? ["SuccessfulExit": false] : keepAlive
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": programArguments,
            "RunAtLoad": runAtLoad,
            "KeepAlive": keepAliveValue,
            "StandardOutPath": standardOutPath,
            "StandardErrorPath": standardErrorPath,
            "ProcessType": "Background",
        ]

        let data = try PropertyListSerialization.data(
            fromPropertyList: dict,
            format: .xml,
            options: 0
        )
        guard let xml = String(data: data, encoding: .utf8) else {
            throw HanTaskError.ipcError("LaunchAgent plist UTF-8 인코딩에 실패했습니다.")
        }
        return xml
    }
}
