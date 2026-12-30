import Darwin
import Foundation

public actor JobManager {
    private enum JobRuntimeState {
        case starting(StartingEntry)
        case running(RunningEntry)

        var generation: UInt64 {
            switch self {
            case .starting(let entry): entry.generation
            case .running(let entry): entry.generation
            }
        }
    }

    private struct StartingEntry {
        let generation: UInt64
        let startedAt: Date
        var cancelled = false
        var spawnedProcess: SpawnedProcess?
        var pendingExitCode: Int32?
    }

    private struct RunningEntry {
        let process: SpawnedProcess
        let runId: Int64
        let generation: UInt64
        let startedAt: Date
        var manuallyStopped: Bool
    }

    private static let lastTickMetaKey = "last_tick_minute"
    private let maxLogBytes: UInt64
    private var nextRestartAt: [String: Date] = [:]
    private let store: SQLiteStore
    private let paths: HanTaskPaths
    private var runtimeStates: [String: JobRuntimeState] = [:]
    private var jobGenerations: [String: UInt64] = [:]
    private var restartTasks: [String: Task<Void, Never>] = [:]
    private var restartCounts: [String: Int] = [:]
    private var lastCronMinuteByJob: [String: Int64] = [:]
    private var lastTickMinute: Int64?
    private var cronLoopTask: Task<Void, Never>?
    private var isShuttingDown = false

    private static func formatTimestamp(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    public init(store: SQLiteStore, paths: HanTaskPaths, maxLogBytes: UInt64 = 10 * 1024 * 1024) {
        self.maxLogBytes = maxLogBytes
        self.store = store
        self.paths = paths
    }

    public func start(enableCronLoop: Bool = true, initialTickDate: Date = Date()) async throws {
        try paths.ensureDirectoriesExist()
        for row in try await store.runningRuns() {
            guard let pid = row.pid, pid > 0, let savedStart = row.processStartTime else { continue }
            func matches() -> Bool {
                guard let live = ProcessIdentity.startTime(forPID: pid) else { return false }
                return abs(live - savedStart) < 1.5
            }
            guard matches() else { continue }
            fputs("[hantaskd] 이전 실행 고아 프로세스 정리(\(row.jobName), pid=\(pid))\n", stderr)
            ProcessRunner.signalGroup(pid: pid, signal: SIGTERM)
            let deadline = ContinuousClock.now + .seconds(1)
            while matches() && .now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if matches() { ProcessRunner.signalGroup(pid: pid, signal: SIGKILL) }
        }
        try await store.markOrphanedRunsStopped(at: Date())
        let persisted = try await store.getMeta(key: Self.lastTickMetaKey).flatMap(Int64.init)
        let initialMinute = Int64(floor(initialTickDate.timeIntervalSince1970 / 60.0))
        lastTickMinute = min(persisted ?? initialMinute, initialMinute)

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

        if enableCronLoop && !isShuttingDown {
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
        nextRestartAt.removeAll()

        let activeNames = Array(runtimeStates.keys)
        for name in activeNames { nextGeneration(for: name) }
        await withTaskGroup(of: Void.self) { group in
            for name in activeNames {
                group.addTask { await self.terminateProcess(forJobName: name) }
            }
        }
    }

    public func setLastTickMinuteForTesting(_ date: Date) {
        lastTickMinute = Int64(floor(date.timeIntervalSince1970 / 60.0))
    }

    // MARK: - Operations

    @discardableResult
    private func nextGeneration(for name: String) -> UInt64 {
        let generation = (jobGenerations[name] ?? 0) + 1
        jobGenerations[name] = generation
        return generation
    }

    private func cancelRestart(_ name: String) {
        nextGeneration(for: name)
        restartTasks.removeValue(forKey: name)?.cancel()
        nextRestartAt.removeValue(forKey: name)
        restartCounts.removeValue(forKey: name)
    }

    private func isJobActive(_ name: String) -> Bool {
        runtimeStates[name] != nil
    }

    private func activePID(for name: String) -> Int32? {
        guard case .running(let entry) = runtimeStates[name] else { return nil }
        return entry.process.pid
    }

    private func checkShutdown() throws {
        if isShuttingDown { throw HanTaskError.ipcError("데몬이 종료 중입니다.") }
    }

    private func listSnapshots() async throws -> [JobStatusSnapshot] {
        let jobs = try await store.listJobs()
        let latestRuns = try await store.latestRunsByJob()
        let now = Date()
        var snapshots: [JobStatusSnapshot] = []
        for job in jobs {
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
                    isRunning: isJobActive(job.name),
                    pid: activePID(for: job.name),
                    lastRun: latestRuns[job.name],
                    nextRunAt: nextRunAt,
                    nextRestartAt: nextRestartAt[job.name],
                    restartCount: restartCounts[job.name] ?? 0,
                    logPath: logPath
                )
            )
        }
        return snapshots
    }

    private func validateJob(_ job: JobDefinition) throws {
        try HanTaskPaths.validateJobName(job.name)
        try JobDefinition.validateEnvironment(job.environment)
        guard !job.command.isEmpty else {
            throw HanTaskError.emptyCommand
        }
        if job.command[0] == "exec" {
            throw HanTaskError.ipcError(
                "exec는 셸 내장 명령입니다. hantaskd는 명령을 직접 실행하므로 'exec' 없이 경로/명령만 입력하세요 (예: /usr/bin/python3 -m http.server 8080)."
            )
        }
        if job.kind == .cron {
            guard let expr = job.cronExpression else {
                throw HanTaskError.invalidCronExpression("")
            }
            _ = try CronExpression(expr)
        }
        if job.workingDirectory != nil {
            let expanded = Self.resolvedWorkingDirectory(job.workingDirectory)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                throw HanTaskError.ipcError("작업 디렉터리가 존재하지 않습니다: \(expanded)")
            }
        }
    }

    private func add(job: JobDefinition) async throws {
        try checkShutdown()
        try validateJob(job)
        try await store.addJob(job)

        if job.enabled && !isShuttingDown {
            switch job.kind {
            case .keepAlive:
                do {
                    try await launch(job: job, trigger: "keep-alive")
                } catch {
                    fputs("[hantaskd] 등록 직후 시작 실패(\(job.name)): \(error.localizedDescription)\n", stderr)
                    _ = try? await store.removeJob(name: job.name)
                    throw error
                }
            case .onLogin, .cron:
                break
            }
        }
    }

    private func update(originalName: String, job: JobDefinition) async throws {
        try checkShutdown()
        try validateJob(job)
        let wasRunning = isJobActive(originalName)
        cancelRestart(originalName)
        lastCronMinuteByJob.removeValue(forKey: originalName)

        let updated = try await store.updateJob(originalName: originalName, job: job)

        guard wasRunning, !updated.enabled || updated.kind != .cron else { return }
        await terminateProcess(forJobName: originalName)
        if updated.enabled && !isShuttingDown {
            try await launch(job: updated, trigger: "config-update")
        }
    }

    private func remove(name: String) async throws {
        cancelRestart(name)
        guard try await store.getJob(name: name) != nil else { throw HanTaskError.jobNotFound(name) }
        lastCronMinuteByJob.removeValue(forKey: name)
        await terminateProcess(forJobName: name)
        _ = try await store.removeJob(name: name)
    }

    private func startJob(name: String) async throws {
        try checkShutdown()
        guard let job = try await store.getJob(name: name) else { throw HanTaskError.jobNotFound(name) }
        guard !isJobActive(name) else { throw HanTaskError.jobAlreadyRunning(name) }
        restartTasks.removeValue(forKey: name)?.cancel()
        restartCounts[name] = 0
        try await launch(job: job, trigger: "manual")
    }

    private func stopJob(name: String) async throws -> Bool {
        cancelRestart(name)
        if isJobActive(name) {
            await terminateProcess(forJobName: name)
            return true
        }
        guard try await store.getJob(name: name) != nil else { throw HanTaskError.jobNotFound(name) }
        return false
    }

    private func setEnabled(name: String, enabled: Bool) async throws {
        if enabled { try checkShutdown() } else { cancelRestart(name) }
        guard let updated = try await store.setJobEnabled(name: name, enabled: enabled) else {
            throw HanTaskError.jobNotFound(name)
        }
        if !enabled {
            await terminateProcess(forJobName: name)
        } else if updated.kind == .keepAlive && !isJobActive(name) && !isShuttingDown {
            restartCounts[name] = 0
            try await launch(job: updated, trigger: "keep-alive")
        }
    }

    // MARK: - Process Lifecycle

    private static func resolvedWorkingDirectory(_ raw: String?) -> String {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        return (raw as NSString).expandingTildeInPath
    }

    private static func resolvedExecutable(_ raw: String) -> String {
        raw.hasPrefix("~") ? (raw as NSString).expandingTildeInPath : raw
    }

    private func rotateLogIfNeeded(at url: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, size.uint64Value >= maxLogBytes else { return }
        let backup = url.appendingPathExtension("1")
        if Darwin.unlink(backup.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try fm.moveItem(at: url, to: backup)
    }

    private func launch(job: JobDefinition, trigger: String) async throws {
        try checkShutdown()
        let name = job.name
        guard !isJobActive(name) else { throw HanTaskError.jobAlreadyRunning(name) }
        nextRestartAt.removeValue(forKey: name)
        let generation = nextGeneration(for: name)
        let startedAt = Date()
        var starting = StartingEntry(generation: generation, startedAt: startedAt)
        runtimeStates[name] = .starting(starting)

        do {
            try paths.ensureDirectoriesExist()
            let logURL = try paths.logFileURL(forJobName: name)
            try rotateLogIfNeeded(at: logURL)
            ProcessRunner.appendLine(
                "[\(Self.formatTimestamp(startedAt))] [hantaskd] start \(name) (trigger=\(trigger))", to: logURL
            )
            guard let raw = job.command.first else { throw HanTaskError.emptyCommand }
            let executable = Self.resolvedExecutable(raw)
            if executable == "exec" { throw HanTaskError.ipcError("exec는 셸 내장 명령입니다.") }
            let direct = executable.contains("/")
            var env = ProcessInfo.processInfo.environment
            if job.environment["PATH"] == nil {
                env["PATH"] = Self.augmentedDefaultPath(existing: env["PATH"])
            }
            env.merge(job.environment) { _, new in new }
            let spawned = try ProcessRunner.spawn(
                executablePath: direct ? executable : "/usr/bin/env",
                arguments: direct ? Array(job.command.dropFirst()) : job.command,
                environment: env,
                workingDirectory: Self.resolvedWorkingDirectory(job.workingDirectory),
                logURL: logURL
            ) { [weak self] code in
                Task { await self?.handleExit(jobName: name, generation: generation, exitCode: code) }
            }
            starting.spawnedProcess = spawned
            runtimeStates[name] = .starting(starting)
            let runId = try await store.recordRunStart(
                jobName: name, pid: spawned.pid, trigger: trigger, startedAt: startedAt,
                processStartTime: ProcessIdentity.startTime(forPID: spawned.pid)
            )
            guard case .starting(let current) = runtimeStates[name], current.generation == generation else {
                await discard(spawned)
                try? await store.recordRunFinish(runId: runId, status: .stopped, exitCode: nil)
                return
            }
            let stopped = current.cancelled || isShuttingDown
            runtimeStates[name] = .running(RunningEntry(
                process: spawned, runId: runId, generation: generation, startedAt: current.startedAt,
                manuallyStopped: stopped
            ))
            if let code = current.pendingExitCode {
                await handleExit(jobName: name, generation: generation, exitCode: code)
            } else if stopped {
                await terminateProcess(forJobName: name)
            }
        } catch {
            if let process = starting.spawnedProcess { await discard(process) }
            if runtimeStates[name]?.generation == generation { runtimeStates[name] = nil }
            throw error
        }
    }

    private func discard(_ process: SpawnedProcess) async {
        process.terminateGroup(signal: SIGTERM)
        for _ in 0..<10 {
            guard process.isAlive() else { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
        process.terminateGroup(signal: SIGKILL)
    }

    private func terminateProcess(forJobName name: String) async {
        guard let state = runtimeStates[name] else { return }
        let process: SpawnedProcess?
        switch state {
        case .starting(var entry):
            entry.cancelled = true
            runtimeStates[name] = .starting(entry)
            process = entry.spawnedProcess
        case .running(var entry):
            entry.manuallyStopped = true
            runtimeStates[name] = .running(entry)
            process = entry.process
        }
        for (signal, seconds) in [(SIGTERM, 3), (SIGKILL, 1)] {
            guard runtimeStates[name]?.generation == state.generation else { return }
            process?.terminateGroup(signal: signal)
            let deadline = ContinuousClock.now + .seconds(seconds)
            while runtimeStates[name]?.generation == state.generation && .now < deadline {
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch { break }
            }
        }
    }

    private func handleExit(jobName: String, generation: UInt64, exitCode: Int32) async {
        guard let state = runtimeStates[jobName], state.generation == generation else { return }
        if case .starting(var starting) = state {
            starting.pendingExitCode = exitCode
            runtimeStates[jobName] = .starting(starting)
            return
        }
        guard case .running(let entry) = state else { return }
        runtimeStates[jobName] = nil

        let finishedAt = Date()
        let status: RunStatus
        if entry.manuallyStopped {
            status = .stopped
        } else if exitCode == 0 {
            status = .succeeded
        } else {
            status = .failed
        }

        do {
            try await store.recordRunFinish(runId: entry.runId, status: status, exitCode: exitCode, finishedAt: finishedAt)
        } catch {
            fputs("[hantaskd] 종료 기록 실패(\(jobName)): \(error.localizedDescription)\n", stderr)
        }
        appendLogLine(
            jobName: jobName,
            line: "[\(Self.formatTimestamp(finishedAt))] [hantaskd] exit \(jobName) (status=\(status.rawValue), code=\(exitCode))\n"
        )

        guard !entry.manuallyStopped, !isShuttingDown, jobGenerations[jobName] == generation else { return }
        if finishedAt.timeIntervalSince(entry.startedAt) >= 60 { restartCounts[jobName] = 0 }
        await scheduleRestart(jobName: jobName, generation: generation, exitCode: exitCode)
    }

    private func scheduleRestart(jobName: String, generation: UInt64, exitCode: Int32) async {
        guard let job = try? await store.getJob(name: jobName), job.enabled,
              jobGenerations[jobName] == generation, !isShuttingDown,
              job.restartPolicy == .always || (job.restartPolicy == .onFailure && exitCode != 0)
        else { return }
        let attempt = restartCounts[jobName] ?? 0
        restartCounts[jobName] = attempt + 1
        let delaySeconds = min(1 << min(attempt, 6), 60)

        appendLogLine(
            jobName: jobName,
            line: "[\(Self.formatTimestamp(Date()))] [hantaskd] retry \(jobName) in \(delaySeconds)s (attempt=\(attempt + 1))\n"
        )

        restartTasks[jobName]?.cancel()
        nextRestartAt[jobName] = Date().addingTimeInterval(TimeInterval(delaySeconds))
        restartTasks[jobName] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                return
            }
            await self?.performScheduledRestart(jobName: jobName, generation: generation)
        }
    }

    private func performScheduledRestart(jobName: String, generation: UInt64) async {
        guard jobGenerations[jobName] == generation, !isShuttingDown, !isJobActive(jobName) else { return }
        restartTasks[jobName] = nil
        nextRestartAt.removeValue(forKey: jobName)
        guard let job = try? await store.getJob(name: jobName), job.enabled,
              jobGenerations[jobName] == generation, !isShuttingDown, !isJobActive(jobName) else { return }
        // launch reserves the next generation before its first suspension.
        let attemptGeneration = generation + 1
        do {
            try await launch(job: job, trigger: "restart")
        } catch {
            appendLogLine(
                jobName: jobName,
                line: "[\(Self.formatTimestamp(Date()))] [hantaskd] restart failed: \(error.localizedDescription)\n"
            )
            do {
                let id = try await store.recordRunStart(jobName: jobName, pid: nil, trigger: "restart")
                try await store.recordRunFinish(runId: id, status: .failed, exitCode: -1)
            } catch {
                fputs("[hantaskd] 재시작 실패 기록 오류(\(jobName)): \(error.localizedDescription)\n", stderr)
            }
            guard !isShuttingDown, jobGenerations[jobName] == attemptGeneration else { return }
            await scheduleRestart(jobName: jobName, generation: attemptGeneration, exitCode: -1)
        }
    }

    // MARK: - Cron

    public func tickCron(now: Date, calendar: Calendar = .current) async {
        guard !isShuttingDown else { return }
        let currentMinute = Int64(floor(now.timeIntervalSince1970 / 60.0))
        let previousMinute = lastTickMinute
        guard previousMinute != currentMinute else { return }

        guard let jobs = try? await store.listJobs() else { return }
        let hasSleepGap = previousMinute.map { $0 < currentMinute - 1 } ?? false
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
                      let firstMissed = cron.nextDate(after: Date(timeIntervalSince1970: Double(prev) * 60), calendar: calendar),
                      firstMissed < currentMinuteStart, firstMissed >= job.createdAt {
                trigger = "missed-cron"
            } else {
                continue
            }

            lastCronMinuteByJob[job.name] = currentMinute

            // Overlap prevention: skip cron run if previous run is still active.
            guard !isJobActive(job.name) else {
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
        lastTickMinute = currentMinute
        try? await store.setMeta(key: Self.lastTickMetaKey, value: String(currentMinute))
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
        guard let url = try? paths.logFileURL(forJobName: jobName) else { return }
        ProcessRunner.appendLine(line, to: url)
    }
}
