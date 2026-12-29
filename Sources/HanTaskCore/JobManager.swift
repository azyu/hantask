import Darwin
import Foundation

public actor JobManager {
    private struct RunningEntry {
        let process: Process
        let runId: Int64
        let startedAt: Date
        var manuallyStopped: Bool = false
    }

    private let store: SQLiteStore
    private let paths: HanTaskPaths
    private var running: [String: RunningEntry] = [:]
    private var restartTasks: [String: Task<Void, Never>] = [:]
    private var restartCounts: [String: Int] = [:]
    private var lastCronMinuteByJob: [String: Int64] = [:]
    private var lastTickMinute: Int64?
    private var cronLoopTask: Task<Void, Never>?
    private var isShuttingDown = false

    private static func formatTimestamp(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    public init(store: SQLiteStore, paths: HanTaskPaths) {
        self.store = store
        self.paths = paths
    }

    public func start(enableCronLoop: Bool = true, initialTickDate: Date = Date()) async throws {
        try paths.ensureDirectoriesExist()
        try await store.markOrphanedRunsStopped(at: Date())
        lastTickMinute = Int64(floor(initialTickDate.timeIntervalSince1970 / 60.0))

        let jobs = try await store.listJobs()
        for job in jobs where job.enabled {
            switch job.kind {
            case .keepAlive:
                do {
                    try await launch(job: job, trigger: "keep-alive")
                } catch {
                    fputs("[hantaskd] 시작 실패(\(job.name)): \(error.localizedDescription)\n", stderr)
                }
            case .onLogin:
                do {
                    try await launch(job: job, trigger: "on-login")
                } catch {
                    fputs("[hantaskd] 로그인 작업 시작 실패(\(job.name)): \(error.localizedDescription)\n", stderr)
                }
            case .cron:
                continue
            }
        }

        if enableCronLoop {
            cronLoopTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled { break }
                    await self?.tickCron(now: Date())
                }
            }
        }
    }

    public func handle(_ request: IPCRequest) async -> IPCResponse {
        do {
            switch request {
            case .ping:
                return .success(message: "pong")
            case .list:
                let snapshots = try await listSnapshots()
                return .success(jobs: snapshots)
            case .add(let job):
                try await add(job: job)
                return .success(message: "작업을 등록했습니다: \(job.name)")
            case .update(let originalName, let job):
                try await update(originalName: originalName, job: job)
                return .success(message: "작업을 수정했습니다: \(job.name)")
            case .remove(let name):
                try await remove(name: name)
                return .success(message: "작업을 삭제했습니다: \(name)")
            case .start(let name):
                try await startJob(name: name)
                return .success(message: "작업을 시작했습니다: \(name)")
            case .stop(let name):
                let wasRunning = try await stopJob(name: name)
                if wasRunning {
                    return .success(message: "작업을 중지했습니다: \(name)")
                } else {
                    return .success(message: "실행 중인 작업이 아니며 대기 중인 재시작을 취소했습니다: \(name)")
                }
            case .setEnabled(let name, let enabled):
                try await setEnabled(name: name, enabled: enabled)
                return .success(message: enabled ? "작업을 활성화했습니다: \(name)" : "작업을 비활성화했습니다: \(name)")
            case .history(let name, let limit):
                guard (try await store.getJob(name: name)) != nil else {
                    throw HanTaskError.jobNotFound(name)
                }
                let runs = try await store.recentRuns(forJobName: name, limit: limit)
                return .success(runs: runs)
            case .logPath(let name):
                try HanTaskPaths.validateJobName(name)
                guard (try await store.getJob(name: name)) != nil else {
                    throw HanTaskError.jobNotFound(name)
                }
                let url = try paths.logFileURL(forJobName: name)
                return .success(logPath: url.path)
            case .shutdown:
                return .success(message: "hantaskd 종료를 시작합니다.")
            }
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    public func shutdown() async {
        isShuttingDown = true
        cronLoopTask?.cancel()
        cronLoopTask = nil

        for (_, task) in restartTasks {
            task.cancel()
        }
        restartTasks.removeAll()

        let activeNames = Array(running.keys)
        for name in activeNames {
            await terminateProcess(forJobName: name)
        }
    }

    public func setLastTickMinuteForTesting(_ date: Date) {
        lastTickMinute = Int64(floor(date.timeIntervalSince1970 / 60.0))
    }

    // MARK: - Operations

    private func listSnapshots() async throws -> [JobStatusSnapshot] {
        let jobs = try await store.listJobs()
        let now = Date()
        var snapshots: [JobStatusSnapshot] = []
        for job in jobs {
            let entry = running[job.name]
            let lastRun = try await store.latestRun(forJobName: job.name)
            let nextRunAt: Date?
            if job.kind == .cron, job.enabled, let expr = job.cronExpression, let cron = try? CronExpression(expr) {
                nextRunAt = cron.nextDate(after: now)
            } else {
                nextRunAt = nil
            }
            let logPath = (try? paths.logFileURL(forJobName: job.name).path) ?? ""
            snapshots.append(
                JobStatusSnapshot(
                    job: job,
                    isRunning: entry != nil,
                    pid: entry?.process.processIdentifier,
                    lastRun: lastRun,
                    nextRunAt: nextRunAt,
                    restartCount: restartCounts[job.name] ?? 0,
                    logPath: logPath
                )
            )
        }
        return snapshots
    }

    private func validateJob(_ job: JobDefinition) throws {
        try HanTaskPaths.validateJobName(job.name)
        guard !job.command.isEmpty else {
            throw HanTaskError.emptyCommand
        }
        if job.command[0] == "exec" {
            throw HanTaskError.ipcError(
                "exec는 셸 내장 명령입니다. hantaskd는 명령을 직접 실행하므로 'exec' 없이 경로/명령만 입력하세요 (예: /opt/homebrew/bin/macmon serve --host 127.0.0.1)."
            )
        }
        if job.kind == .cron {
            guard let expr = job.cronExpression else {
                throw HanTaskError.invalidCronExpression("")
            }
            _ = try CronExpression(expr)
        }
        if let cwd = job.workingDirectory {
            let expanded = (cwd as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                throw HanTaskError.ipcError("작업 디렉터리가 존재하지 않습니다: \(expanded)")
            }
        }
    }

    private func add(job: JobDefinition) async throws {
        try validateJob(job)
        try await store.addJob(job)

        if job.enabled && !isShuttingDown {
            switch job.kind {
            case .keepAlive:
                do {
                    try await launch(job: job, trigger: "keep-alive")
                } catch {
                    fputs("[hantaskd] 등록 직후 시작 실패(\(job.name)): \(error.localizedDescription)\n", stderr)
                    throw error
                }
            case .onLogin, .cron:
                break
            }
        }
    }

    private func update(originalName: String, job: JobDefinition) async throws {
        try validateJob(job)
        let wasRunning = running[originalName] != nil
        restartTasks[originalName]?.cancel()
        restartTasks.removeValue(forKey: originalName)
        restartCounts[originalName] = 0
        lastCronMinuteByJob.removeValue(forKey: originalName)

        let updated = try await store.updateJob(originalName: originalName, job: job)

        if wasRunning {
            await terminateProcess(forJobName: originalName)
        }

        if updated.enabled && !isShuttingDown && (updated.kind == .keepAlive || (wasRunning && updated.kind != .cron)) {
            try await launch(job: updated, trigger: "config-update")
        }
    }

    private func remove(name: String) async throws {
        guard (try await store.getJob(name: name)) != nil else {
            throw HanTaskError.jobNotFound(name)
        }
        restartTasks[name]?.cancel()
        restartTasks.removeValue(forKey: name)
        restartCounts.removeValue(forKey: name)
        lastCronMinuteByJob.removeValue(forKey: name)

        if running[name] != nil {
            await terminateProcess(forJobName: name)
        }
        _ = try await store.removeJob(name: name)
    }

    private func startJob(name: String) async throws {
        guard let job = try await store.getJob(name: name) else {
            throw HanTaskError.jobNotFound(name)
        }
        guard running[name] == nil else {
            throw HanTaskError.jobAlreadyRunning(name)
        }
        restartTasks[name]?.cancel()
        restartTasks.removeValue(forKey: name)
        restartCounts[name] = 0
        try await launch(job: job, trigger: "manual")
    }

    private func stopJob(name: String) async throws -> Bool {
        guard (try await store.getJob(name: name)) != nil else {
            throw HanTaskError.jobNotFound(name)
        }
        restartTasks[name]?.cancel()
        restartTasks.removeValue(forKey: name)
        restartCounts[name] = 0

        guard running[name] != nil else {
            return false
        }
        await terminateProcess(forJobName: name)
        return true
    }

    private func setEnabled(name: String, enabled: Bool) async throws {
        guard let updated = try await store.setJobEnabled(name: name, enabled: enabled) else {
            throw HanTaskError.jobNotFound(name)
        }
        if !enabled {
            restartTasks[name]?.cancel()
            restartTasks.removeValue(forKey: name)
            restartCounts[name] = 0
            if running[name] != nil {
                await terminateProcess(forJobName: name)
            }
        } else if updated.kind == .keepAlive && running[name] == nil && !isShuttingDown {
            restartCounts[name] = 0
            try await launch(job: updated, trigger: "keep-alive")
        }
    }

    // MARK: - Process Lifecycle

    private func launch(job: JobDefinition, trigger: String) async throws {
        guard running[job.name] == nil else {
            throw HanTaskError.jobAlreadyRunning(job.name)
        }

        try paths.ensureDirectoriesExist()
        let logURL = try paths.logFileURL(forJobName: job.name)
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: logURL)
        let startedAt = Date()
        let banner = "[\(Self.formatTimestamp(startedAt))] [hantaskd] start \(job.name) (trigger=\(trigger))\n"
        do {
            try logHandle.seekToEnd()
            if let bannerData = banner.data(using: .utf8) {
                try logHandle.write(contentsOf: bannerData)
            }
        } catch {
            try? logHandle.close()
            throw error
        }

        let executable = job.command[0]
        if executable == "exec" {
            try? logHandle.close()
            throw HanTaskError.ipcError(
                "exec는 셸 내장 명령입니다. hantaskd는 명령을 직접 실행하므로 'exec' 없이 경로/명령만 입력하세요 (예: /opt/homebrew/bin/macmon serve --host 127.0.0.1)."
            )
        }
        let process = Process()
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = Array(job.command.dropFirst())
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = job.command
        }

        var env = ProcessInfo.processInfo.environment
        if job.environment["PATH"] == nil {
            env["PATH"] = Self.augmentedDefaultPath(existing: env["PATH"])
        }
        for (k, v) in job.environment {
            env[k] = v
        }
        process.environment = env

        if let cwd = job.workingDirectory {
            let expanded = (cwd as NSString).expandingTildeInPath
            process.currentDirectoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        }

        process.standardOutput = logHandle
        process.standardError = logHandle

        do {
            try process.run()
        } catch {
            try? logHandle.close()
            throw HanTaskError.ipcError("프로세스 실행 실패(\(job.name)): \(error.localizedDescription)")
        }

        // Child process inherits duplicated fd; close parent handle promptly.
        try? logHandle.close()

        let pid = process.processIdentifier
        let runId = try await store.recordRunStart(jobName: job.name, pid: pid, trigger: trigger, startedAt: startedAt)
        running[job.name] = RunningEntry(process: process, runId: runId, startedAt: startedAt, manuallyStopped: false)

        let jobName = job.name
        process.terminationHandler = { [weak self] proc in
            let exitCode = proc.terminationStatus
            Task {
                await self?.handleExit(jobName: jobName, runId: runId, exitCode: exitCode)
            }
        }
    }

    private func terminateProcess(forJobName name: String) async {
        guard var entry = running[name] else { return }
        entry.manuallyStopped = true
        running[name] = entry

        let pid = entry.process.processIdentifier
        if entry.process.isRunning {
            _ = Darwin.kill(pid, SIGTERM)
        }

        // Wait up to 3 seconds for graceful exit before escalating to SIGKILL.
        for _ in 0..<30 {
            if running[name]?.runId != entry.runId {
                return
            }
            if !entry.process.isRunning {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        if running[name]?.runId == entry.runId && entry.process.isRunning {
            _ = Darwin.kill(pid, SIGKILL)
        }

        for _ in 0..<10 {
            if running[name]?.runId != entry.runId {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func handleExit(jobName: String, runId: Int64, exitCode: Int32) async {
        guard let entry = running[jobName], entry.runId == runId else {
            return
        }
        running.removeValue(forKey: jobName)

        let finishedAt = Date()
        let status: RunStatus
        if entry.manuallyStopped {
            status = .stopped
        } else if exitCode == 0 {
            status = .succeeded
        } else {
            status = .failed
        }

        try? await store.recordRunFinish(runId: runId, status: status, exitCode: exitCode, finishedAt: finishedAt)
        appendLogLine(
            jobName: jobName,
            line: "[\(Self.formatTimestamp(finishedAt))] [hantaskd] exit \(jobName) (status=\(status.rawValue), code=\(exitCode))\n"
        )

        guard !entry.manuallyStopped, !isShuttingDown else { return }
        guard let job = try? await store.getJob(name: jobName), job.enabled else { return }

        let shouldRestart: Bool
        switch job.restartPolicy {
        case .never:
            shouldRestart = false
        case .onFailure:
            shouldRestart = exitCode != 0
        case .always:
            shouldRestart = true
        }
        guard shouldRestart else { return }

        let runtime = finishedAt.timeIntervalSince(entry.startedAt)
        if runtime >= 60 {
            restartCounts[jobName] = 0
        }
        let attempt = restartCounts[jobName] ?? 0
        restartCounts[jobName] = attempt + 1
        let delaySeconds = min(1 << min(attempt, 6), 60)

        appendLogLine(
            jobName: jobName,
            line: "[\(Self.formatTimestamp(finishedAt))] [hantaskd] retry \(jobName) in \(delaySeconds)s (attempt=\(attempt + 1))\n"
        )

        restartTasks[jobName]?.cancel()
        restartTasks[jobName] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                return
            }
            await self?.performScheduledRestart(jobName: jobName)
        }
    }

    private func performScheduledRestart(jobName: String) async {
        restartTasks.removeValue(forKey: jobName)
        guard !isShuttingDown, running[jobName] == nil else { return }
        guard let job = try? await store.getJob(name: jobName), job.enabled else { return }
        do {
            try await launch(job: job, trigger: "restart")
        } catch {
            appendLogLine(
                jobName: jobName,
                line: "[\(Self.formatTimestamp(Date()))] [hantaskd] restart failed: \(error.localizedDescription)\n"
            )
        }
    }

    // MARK: - Cron

    public func tickCron(now: Date, calendar: Calendar = .current) async {
        guard !isShuttingDown else { return }
        let currentMinute = Int64(floor(now.timeIntervalSince1970 / 60.0))
        let previousMinute = lastTickMinute
        defer { lastTickMinute = currentMinute }

        guard let jobs = try? await store.listJobs() else { return }
        let hasSleepGap = previousMinute.map { currentMinute - $0 > 1 } ?? false
        let currentMinuteStart = Date(timeIntervalSince1970: Double(currentMinute * 60))

        for job in jobs where job.kind == .cron && job.enabled {
            guard let expr = job.cronExpression, let cron = try? CronExpression(expr) else { continue }
            guard lastCronMinuteByJob[job.name] != currentMinute else { continue }

            let trigger: String
            if cron.matches(now, calendar: calendar) {
                trigger = "cron"
            } else if hasSleepGap,
                      job.missedSchedulePolicy == .runOnce,
                      let prev = previousMinute,
                      let firstMissed = cron.nextDate(after: Date(timeIntervalSince1970: Double(prev * 60)), calendar: calendar),
                      firstMissed < currentMinuteStart {
                trigger = "missed-cron"
            } else {
                continue
            }

            lastCronMinuteByJob[job.name] = currentMinute

            // Overlap prevention: skip cron run if previous run is still active.
            guard running[job.name] == nil else {
                appendLogLine(
                    jobName: job.name,
                    line: "[\(Self.formatTimestamp(now))] [hantaskd] skip \(trigger) \(job.name) (already running)\n"
                )
                continue
            }

            do {
                try await launch(job: job, trigger: trigger)
            } catch {
                appendLogLine(
                    jobName: job.name,
                    line: "[\(Self.formatTimestamp(now))] [hantaskd] \(trigger) launch failed: \(error.localizedDescription)\n"
                )
            }
        }
    }

    private static func augmentedDefaultPath(existing: String?) -> String {
        var components = (existing ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":")
            .map(String.init)
        let extras = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        for dir in extras where !components.contains(dir) {
            components.append(dir)
        }
        return components.joined(separator: ":")
    }

    private func appendLogLine(jobName: String, line: String) {
        guard let url = try? paths.logFileURL(forJobName: jobName),
              let data = line.data(using: .utf8)
        else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
