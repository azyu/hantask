import Foundation

public enum JobKind: String, Codable, Sendable, Equatable {
    case keepAlive = "keep-alive"
    case cron = "cron"
    case onLogin = "on-login"
}

public enum MissedSchedulePolicy: String, Codable, Sendable, Equatable, CaseIterable {
    case skip = "skip"
    case runOnce = "run-once"
}

public enum RestartPolicy: String, Codable, Sendable, Equatable, CaseIterable {
    case never = "never"
    case onFailure = "on-failure"
    case always = "always"
}

public struct JobDefinition: Codable, Sendable, Equatable {
    public let name: String
    public let kind: JobKind
    public let command: [String]
    public let cronExpression: String?
    public let workingDirectory: String?
    public let environment: [String: String]
    public let restartPolicy: RestartPolicy
    public let missedSchedulePolicy: MissedSchedulePolicy
    public let enabled: Bool
    public let createdAt: Date
    public let updatedAt: Date

    public static func defaultRestartPolicy(for kind: JobKind) -> RestartPolicy {
        kind == .keepAlive ? .onFailure : .never
    }

    public static func validateEnvironment(_ environment: [String: String]) throws {
        for key in environment.keys.sorted() {
            if key.isEmpty || key.contains("=") || key.contains(where: \.isWhitespace) {
                throw HanTaskError.invalidEnvironmentEntry(key)
            }
        }
    }

    public init(
        name: String,
        kind: JobKind,
        command: [String],
        cronExpression: String? = nil,
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        restartPolicy: RestartPolicy? = nil,
        missedSchedulePolicy: MissedSchedulePolicy = .skip,
        enabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.name = name
        self.kind = kind
        self.command = command
        self.cronExpression = cronExpression
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.restartPolicy = restartPolicy ?? Self.defaultRestartPolicy(for: kind)
        self.missedSchedulePolicy = missedSchedulePolicy
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum RunStatus: String, Codable, Sendable, Equatable {
    case running = "running"
    case succeeded = "succeeded"
    case failed = "failed"
    case stopped = "stopped"
}

public struct JobRun: Codable, Sendable, Equatable {
    public let id: Int64
    public let jobName: String
    public let pid: Int32?
    public let status: RunStatus
    public let startedAt: Date
    public let finishedAt: Date?
    public let exitCode: Int32?
    public let trigger: String

    public init(
        id: Int64,
        jobName: String,
        pid: Int32?,
        status: RunStatus,
        startedAt: Date,
        finishedAt: Date? = nil,
        exitCode: Int32? = nil,
        trigger: String
    ) {
        self.id = id
        self.jobName = jobName
        self.pid = pid
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.exitCode = exitCode
        self.trigger = trigger
    }
}

public struct JobStatusSnapshot: Codable, Sendable, Equatable {
    public let job: JobDefinition
    public let isRunning: Bool
    public let pid: Int32?
    public let lastRun: JobRun?
    public let nextRunAt: Date?
    public let nextRestartAt: Date?
    public let restartCount: Int
    public let logPath: String

    public init(
        job: JobDefinition,
        isRunning: Bool,
        pid: Int32?,
        lastRun: JobRun?,
        nextRunAt: Date?,
        nextRestartAt: Date? = nil,
        restartCount: Int,
        logPath: String
    ) {
        self.job = job
        self.isRunning = isRunning
        self.pid = pid
        self.lastRun = lastRun
        self.nextRunAt = nextRunAt
        self.nextRestartAt = nextRestartAt
        self.restartCount = restartCount
        self.logPath = logPath
    }
}

public enum HanTaskError: Error, LocalizedError, Sendable, Equatable {
    case invalidJobName(String)
    case emptyCommand
    case invalidCronExpression(String)
    case jobAlreadyExists(String)
    case jobNotFound(String)
    case jobAlreadyRunning(String)
    case invalidEnvironmentEntry(String)
    case databaseError(String)
    case ipcError(String)
    case socketPathTooLong(String)
    case daemonAlreadyRunning(String)
    case daemonNotRunning(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJobName(let name):
            return "유효하지 않은 작업 이름입니다: '\(name)' (영문/숫자로 시작, 영문·숫자·._- 만 허용, 최대 64자)"
        case .emptyCommand:
            return "실행할 명령이 비어 있습니다."
        case .invalidCronExpression(let expr):
            return "유효하지 않은 cron 표현식입니다: '\(expr)'"
        case .jobAlreadyExists(let name):
            return "이미 등록된 작업입니다: '\(name)'"
        case .jobNotFound(let name):
            return "작업을 찾을 수 없습니다: '\(name)'"
        case .jobAlreadyRunning(let name):
            return "작업이 이미 실행 중입니다: '\(name)'"
        case .invalidEnvironmentEntry(let entry):
            return "유효하지 않은 환경 변수 형식입니다: '\(entry)' (KEY=VALUE 형식 필요)"
        case .databaseError(let message):
            return "데이터베이스 오류: \(message)"
        case .ipcError(let message):
            return "IPC 오류: \(message)"
        case .socketPathTooLong(let path):
            return "Unix 소켓 경로가 너무 깁니다(104바이트 제한): \(path)"
        case .daemonAlreadyRunning(let path):
            return "이미 실행 중인 hantaskd가 소켓을 사용 중입니다: \(path)"
        case .daemonNotRunning(let path):
            return "hantaskd에 연결할 수 없습니다(소켓: \(path)). 데몬이 실행 중인지 확인하세요."
        }
    }
}
