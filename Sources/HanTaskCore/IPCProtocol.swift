import Foundation

public enum IPCRequest: Codable, Sendable {
    case ping
    case list
    case add(JobDefinition)
    case update(originalName: String, job: JobDefinition)
    case remove(name: String)
    case start(name: String)
    case stop(name: String)
    case setEnabled(name: String, enabled: Bool)
    case history(name: String, limit: Int)
    case logPath(name: String)
    case shutdown
}

public struct IPCResponse: Codable, Sendable {
    public let ok: Bool
    public let message: String?
    public let jobs: [JobStatusSnapshot]?
    public let runs: [JobRun]?
    public let logPath: String?
    public let error: String?

    public init(
        ok: Bool,
        message: String? = nil,
        jobs: [JobStatusSnapshot]? = nil,
        runs: [JobRun]? = nil,
        logPath: String? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.message = message
        self.jobs = jobs
        self.runs = runs
        self.logPath = logPath
        self.error = error
    }

    public static func success(
        message: String? = nil,
        jobs: [JobStatusSnapshot]? = nil,
        runs: [JobRun]? = nil,
        logPath: String? = nil
    ) -> IPCResponse {
        IPCResponse(ok: true, message: message, jobs: jobs, runs: runs, logPath: logPath, error: nil)
    }

    public static func failure(_ error: String) -> IPCResponse {
        IPCResponse(ok: false, error: error)
    }
}

public enum IPCCoding {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
