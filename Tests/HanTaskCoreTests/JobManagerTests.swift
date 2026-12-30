import Darwin
import Foundation
import HanTaskCore
import XCTest

final class JobManagerTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func utcDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0))!
    }

    private func makeFixture() throws -> (URL, HanTaskPaths, SQLiteStore, JobManager) {
        let dir = URL(fileURLWithPath: "/tmp/ht-jm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let paths = HanTaskPaths(homeDirectory: dir)
        let store = try SQLiteStore(databaseURL: paths.databaseURL)
        let manager = JobManager(store: store, paths: paths)
        return (dir, paths, store, manager)
    }

    func testOnLoginJobRunsOnceAndPropagatesCwdAndEnv() async throws {
        let (dir, paths, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        let job = JobDefinition(
            name: "login-check",
            kind: .onLogin,
            command: ["/bin/sh", "-c", "pwd; echo $HANTASK_TEST_VAL"],
            workingDirectory: "/tmp",
            environment: ["HANTASK_TEST_VAL": "hello42"]
        )
        try await store.addJob(job)
        try await manager.start(enableCronLoop: false)

        // Wait briefly for child process to complete.
        var completed = false
        for _ in 0..<30 {
            if let latest = try await store.latestRun(forJobName: "login-check"), latest.status == .succeeded {
                completed = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        await manager.shutdown()

        XCTAssertTrue(completed, "on-login job should complete with succeeded status")
        let latest = try await store.latestRun(forJobName: "login-check")
        XCTAssertEqual(latest?.trigger, "on-login")

        let logURL = try paths.logFileURL(forJobName: "login-check")
        let logContent = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logContent.contains("/tmp"), "Expected cwd /tmp (or /private/tmp) in log: \(logContent)")
        XCTAssertTrue(logContent.contains("hello42"), "Expected env value in log: \(logContent)")
    }

    func testCronExecutionAndOverlapPrevention() async throws {
        let (dir, _, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = utcDate(year: 2026, month: 12, day: 29, hour: 10, minute: 0)
        try await manager.start(enableCronLoop: false, initialTickDate: base)

        let cronJob = JobDefinition(
            name: "overlap-cron",
            kind: .cron,
            command: ["/bin/sleep", "10"],
            cronExpression: "* * * * *"
        )
        _ = await manager.handle(.add(cronJob))

        let tick1 = utcDate(year: 2026, month: 12, day: 29, hour: 10, minute: 1)
        await manager.tickCron(now: tick1, calendar: utcCalendar)
        // Same minute second tick -> must not re-fire.
        await manager.tickCron(now: tick1.addingTimeInterval(20), calendar: utcCalendar)
        // Next minute while still running -> overlap prevention must skip.
        let tick2 = utcDate(year: 2026, month: 12, day: 29, hour: 10, minute: 2)
        await manager.tickCron(now: tick2, calendar: utcCalendar)

        let runs = try await store.recentRuns(forJobName: "overlap-cron", limit: 10)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.trigger, "cron")

        await manager.shutdown()
    }

    func testMissedSchedulePolicySkipVsRunOnce() async throws {
        let (dir, _, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        let startAt = utcDate(year: 2026, month: 12, day: 29, hour: 2, minute: 55)
        try await manager.start(enableCronLoop: false, initialTickDate: startAt)

        let skipJob = JobDefinition(
            name: "missed-skip",
            kind: .cron,
            command: ["/bin/echo", "skip"],
            cronExpression: "0 3 * * *",
            missedSchedulePolicy: .skip,
            createdAt: startAt
        )
        let runOnceJob = JobDefinition(
            name: "missed-run",
            kind: .cron,
            command: ["/bin/echo", "run"],
            cronExpression: "0 3 * * *",
            missedSchedulePolicy: .runOnce,
            createdAt: startAt
        )
        _ = await manager.handle(.add(skipJob))
        _ = await manager.handle(.add(runOnceJob))

        // Jump past 03:00 to 03:10 to simulate sleep across scheduled minute.
        let wakeAt = utcDate(year: 2026, month: 12, day: 29, hour: 3, minute: 10)
        await manager.tickCron(now: wakeAt, calendar: utcCalendar)

        try await Task.sleep(for: .milliseconds(250))

        let skipRuns = try await store.recentRuns(forJobName: "missed-skip", limit: 10)
        let runOnceRuns = try await store.recentRuns(forJobName: "missed-run", limit: 10)
        XCTAssertEqual(skipRuns.count, 0)
        XCTAssertEqual(runOnceRuns.count, 1)
        XCTAssertEqual(runOnceRuns.first?.trigger, "missed-cron")

        await manager.shutdown()
    }

    func testEnableDisableLifecycle() async throws {
        let (dir, _, _, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await manager.start(enableCronLoop: false)
        let job = JobDefinition(
            name: "toggle-me",
            kind: .keepAlive,
            command: ["/bin/sleep", "30"]
        )
        let addResp = await manager.handle(.add(job))
        XCTAssertTrue(addResp.ok)

        var listResp = await manager.handle(.list)
        XCTAssertEqual(listResp.jobs?.first?.isRunning, true)

        let disableResp = await manager.handle(.setEnabled(name: "toggle-me", enabled: false))
        XCTAssertTrue(disableResp.ok)
        listResp = await manager.handle(.list)
        XCTAssertEqual(listResp.jobs?.first?.isRunning, false)
        XCTAssertEqual(listResp.jobs?.first?.job.enabled, false)

        let enableResp = await manager.handle(.setEnabled(name: "toggle-me", enabled: true))
        XCTAssertTrue(enableResp.ok)
        listResp = await manager.handle(.list)
        XCTAssertEqual(listResp.jobs?.first?.isRunning, true)
        XCTAssertEqual(listResp.jobs?.first?.job.enabled, true)

        await manager.shutdown()
    }

    func testUpdateRunningKeepAliveRestartsWithNewConfig() async throws {
        let (dir, paths, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await manager.start(enableCronLoop: false)
        let initial = JobDefinition(
            name: "edit-worker",
            kind: .keepAlive,
            command: ["/bin/sh", "-c", "echo $VER; sleep 30"],
            environment: ["VER": "first"]
        )
        let addResp = await manager.handle(.add(initial))
        XCTAssertTrue(addResp.ok)
        let pid1 = (await manager.handle(.list)).jobs?.first?.pid
        XCTAssertNotNil(pid1)

        // Wait until the first process writes its output before sending SIGTERM via update.
        let logURL = try paths.logFileURL(forJobName: "edit-worker")
        for _ in 0..<20 {
            if let text = try? String(contentsOf: logURL, encoding: .utf8), text.contains("first") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let updated = JobDefinition(
            name: "edit-worker",
            kind: .keepAlive,
            command: ["/bin/sh", "-c", "echo $VER; sleep 30"],
            environment: ["VER": "second"]
        )
        let updateResp = await manager.handle(.update(originalName: "edit-worker", job: updated))
        XCTAssertTrue(updateResp.ok)
        let pid2 = (await manager.handle(.list)).jobs?.first?.pid
        XCTAssertNotNil(pid2)
        XCTAssertNotEqual(pid1, pid2)

        try await Task.sleep(for: .milliseconds(150))
        let runs = try await store.recentRuns(forJobName: "edit-worker", limit: 10)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs.first?.trigger, "config-update")

        let logContent = try String(contentsOf: paths.logFileURL(forJobName: "edit-worker"), encoding: .utf8)
        XCTAssertTrue(logContent.contains("first"), "Log missing initial output: \(logContent)")
        XCTAssertTrue(logContent.contains("second"), "Log missing updated output: \(logContent)")

        await manager.shutdown()
    }

    func testRejectsShellBuiltinExec() async throws {
        let (dir, _, _, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await manager.start(enableCronLoop: false)
        let bad = JobDefinition(
            name: "bad-exec",
            kind: .keepAlive,
            command: ["exec", "/opt/homebrew/bin/macmon", "serve", "--host", "127.0.0.1"]
        )
        let resp = await manager.handle(.add(bad))
        XCTAssertFalse(resp.ok)
        XCTAssertTrue(resp.error?.contains("exec") == true)
        await manager.shutdown()
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<120 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for process state")
    }

    func testConcurrentStartSpawnsOnlyOneProcess() async throws {
        let (dir, _, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.addJob(JobDefinition(name: "one", kind: .keepAlive, command: ["/bin/sleep", "30"], enabled: false))
        let responses = await withTaskGroup(of: IPCResponse.self) { group in
            for _ in 0..<5 {
                group.addTask { await manager.handle(.start(name: "one")) }
            }
            var results: [IPCResponse] = []
            for await response in group { results.append(response) }
            return results
        }
        await manager.shutdown()
        XCTAssertEqual(responses.filter(\.ok).count, 1)
        XCTAssertEqual(responses.filter { $0.error == HanTaskError.jobAlreadyRunning("one").localizedDescription }.count, 4)
        let runs = try await store.recentRuns(forJobName: "one")
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.exitCode, 128 + SIGTERM)
    }

    func testStopKillsGrandchildProcessGroup() async throws {
        let (dir, paths, _, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = try paths.logFileURL(forJobName: "tree")
        let job = JobDefinition(name: "tree", kind: .keepAlive, command: ["/bin/sh", "-c", "sleep 30 & echo $!; wait"])
        let added = await manager.handle(.add(job))
        XCTAssertTrue(added.ok)
        var child: Int32?
        try await eventually {
            child = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { Int32($0) }.first
            return child != nil
        }
        let stopped = await manager.handle(.stop(name: "tree"))
        XCTAssertTrue(stopped.ok)
        let pid = try XCTUnwrap(child)
        try await eventually { Darwin.kill(pid, 0) != 0 && errno == ESRCH }
    }

    private func startIgnoringTerm(_ name: String, paths: HanTaskPaths, manager: JobManager) async throws {
        let log = try paths.logFileURL(forJobName: name)
        let job = JobDefinition(name: name, kind: .keepAlive, command: ["/bin/sh", "-c", "trap \"\" TERM; echo ready; sleep 30"])
        let added = await manager.handle(.add(job))
        XCTAssertTrue(added.ok)
        try await eventually { try String(contentsOf: log, encoding: .utf8).contains("ready") }
    }

    func testStopEscalatesToSIGKILLWhenSIGTERMIsIgnored() async throws {
        let (dir, paths, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startIgnoringTerm("ignore", paths: paths, manager: manager)
        let before = await manager.handle(.list)
        let pid = try XCTUnwrap(before.jobs?.first?.pid)
        let stopped = await manager.handle(.stop(name: "ignore"))
        XCTAssertTrue(stopped.ok)
        let after = await manager.handle(.list)
        XCTAssertEqual(after.jobs?.first?.isRunning, false)
        XCTAssertTrue(Darwin.kill(pid, 0) != 0 && errno == ESRCH)
        let run = try await store.latestRun(forJobName: "ignore")
        XCTAssertEqual(run?.exitCode, 128 + SIGKILL)
        XCTAssertEqual(run?.status, .stopped)
    }

    func testShortLivedProcessDoesNotWedgeRunningState() async throws {
        let (dir, _, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.addJob(JobDefinition(name: "fast", kind: .onLogin, command: ["/usr/bin/true"]))
        let started = await manager.handle(.start(name: "fast"))
        XCTAssertTrue(started.ok)
        try await eventually { try await store.latestRun(forJobName: "fast")?.status == .succeeded }
        let list = await manager.handle(.list)
        XCTAssertEqual(list.jobs?.first?.isRunning, false)
    }

    func testExponentialBackoffRestartAndStopCancelsPendingRestart() async throws {
        let (dir, _, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = JobDefinition(name: "retry", kind: .keepAlive, command: ["/bin/sh", "-c", "exit 1"], restartPolicy: .onFailure)
        let added = await manager.handle(.add(job))
        XCTAssertTrue(added.ok)
        try await eventually {
            let runs = try await store.recentRuns(forJobName: "retry")
            return runs.count >= 2 && runs.first?.status == .failed
        }
        try await eventually { await manager.handle(.list).jobs?.first?.nextRestartAt != nil }
        let stopped = await manager.handle(.stop(name: "retry"))
        let snapshot = await manager.handle(.list)
        XCTAssertNil(snapshot.jobs?.first?.nextRestartAt)
        XCTAssertTrue(stopped.ok)
        let before = try await store.recentRuns(forJobName: "retry")
        XCTAssertEqual(before.first?.trigger, "restart")
        guard before.count >= 2 else { return XCTFail("Expected a retry") }
        XCTAssertGreaterThanOrEqual(before[0].startedAt.timeIntervalSince(before[1].startedAt), 0.95)
        try await Task.sleep(for: .milliseconds(2200))
        let after = try await store.recentRuns(forJobName: "retry")
        XCTAssertEqual(after.count, before.count)
        await manager.shutdown()
    }

    func testStartupOnlyTerminatesOrphansWithMatchingStartTime() async throws {
        let (dir, paths, store, _) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = JobDefinition(name: "orphan", kind: .keepAlive, command: ["/bin/sleep", "30"], enabled: false)
        try await store.addJob(job)
        try paths.ensureDirectoriesExist()
        let process = try ProcessRunner.spawn(
            executablePath: "/bin/sleep", arguments: ["30"], environment: [:],
            workingDirectory: nil, logURL: paths.logFileURL(forJobName: job.name)
        ) { _ in }
        defer { process.terminateGroup(signal: SIGKILL) }
        let start = try XCTUnwrap(ProcessIdentity.startTime(forPID: process.pid))
        for saved in [nil, start - 10, start] {
            _ = try await store.recordRunStart(jobName: job.name, pid: process.pid, trigger: "manual", processStartTime: saved)
            let daemon = JobManager(store: store, paths: paths)
            try await daemon.start(enableCronLoop: false)
            let latest = try await store.latestRun(forJobName: job.name)
            XCTAssertEqual(latest?.status, .stopped)
            if saved != start { XCTAssertTrue(process.isAlive()) }
        }
        try await eventually { !process.isAlive() }
    }

    func testParallelShutdownCompletesWithinSingleTimeoutBudget() async throws {
        let (dir, paths, _, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 1...3 {
            try await startIgnoringTerm("worker-\(index)", paths: paths, manager: manager)
        }
        let start = ContinuousClock.now
        await manager.shutdown()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(7500))
        let list = await manager.handle(.list)
        XCTAssertEqual(list.jobs?.filter(\.isRunning).count, 0)
    }

    func testAddKeepAliveRollsBackOnSpawnFailure() async throws {
        let (dir, _, _, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failed = await manager.handle(.add(JobDefinition(name: "retry", kind: .keepAlive, command: ["/nonexistent/bin/foo"])))
        XCTAssertFalse(failed.ok)
        let retry = await manager.handle(.add(JobDefinition(name: "retry", kind: .keepAlive, command: ["/bin/sleep", "30"])))
        XCTAssertTrue(retry.ok)
        await manager.shutdown()
    }

    func testUpdateSemanticsPreserveStoppedKeepAliveAndRunningCron() async throws {
        let (dir, _, _, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for kind in [JobKind.keepAlive, .cron] {
            let name = kind.rawValue
            let cron = kind == .cron ? "* * * * *" : nil
            let job = JobDefinition(name: name, kind: kind, command: ["/bin/sleep", "30"], cronExpression: cron)
            let added = await manager.handle(.add(job))
            XCTAssertTrue(added.ok)
            let action = await manager.handle(kind == .cron ? .start(name: name) : .stop(name: name))
            XCTAssertTrue(action.ok)
            let before = await manager.handle(.list).jobs?.first { $0.job.name == name }
            XCTAssertEqual(before?.isRunning, kind == .cron)
            let edited = JobDefinition(name: name, kind: kind, command: ["/bin/sleep", "20"], cronExpression: cron)
            let saved = await manager.handle(.update(originalName: name, job: edited))
            XCTAssertTrue(saved.ok)
            let after = await manager.handle(.list).jobs?.first { $0.job.name == name }
            XCTAssertEqual(after?.job.command, edited.command)
            XCTAssertEqual(after?.pid, before?.pid)
            XCTAssertEqual(after?.isRunning, kind == .cron)
        }
        await manager.shutdown()
    }

    func testTildeExecutableAndDefaultHomeCwd() async throws {
        let (dir, paths, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let executable = "~/" + String(repeating: "../", count: home.pathComponents.count - 1) + "bin/pwd"
        let added = await manager.handle(.add(JobDefinition(name: "pwd", kind: .keepAlive, command: [executable])))
        XCTAssertTrue(added.ok)
        try await eventually { try await store.latestRun(forJobName: "pwd")?.status == .succeeded }
        let log = try String(contentsOf: paths.logFileURL(forJobName: "pwd"), encoding: .utf8)
        XCTAssertTrue(log.split(separator: "\n").contains(Substring(home.path)))
        await manager.shutdown()
    }

    func testTickCronPersistsLastTickAndSkipsUnchangedMinute() async throws {
        let (dir, paths, store, manager) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = utcDate(year: 2026, month: 12, day: 29, hour: 2, minute: 58)
        try await manager.start(enableCronLoop: false, initialTickDate: base)
        let tick = base.addingTimeInterval(60)
        await manager.tickCron(now: tick, calendar: utcCalendar)
        let saved = try await store.getMeta(key: "last_tick_minute")
        XCTAssertEqual(saved, String(Int64(tick.timeIntervalSince1970 / 60)))
        try await store.addJob(JobDefinition(name: "same", kind: .cron, command: ["/bin/pwd"], cronExpression: "59 2 * * *"))
        await manager.tickCron(now: tick.addingTimeInterval(10), calendar: utcCalendar)
        let same = try await store.latestRun(forJobName: "same")
        XCTAssertNil(same)
        await manager.shutdown()

        let reopened = try SQLiteStore(databaseURL: paths.databaseURL)
        for (name, seconds) in [("due", 120.0), ("late", 121.0)] {
            try await reopened.addJob(JobDefinition(
                name: name, kind: .cron, command: ["/bin/pwd"], cronExpression: "0 3 * * *",
                missedSchedulePolicy: .runOnce, createdAt: base.addingTimeInterval(seconds)
            ))
        }
        let restarted = JobManager(store: reopened, paths: paths)
        let wake = base.addingTimeInterval(600)
        try await restarted.start(enableCronLoop: false, initialTickDate: wake)
        let before = try await reopened.latestRunsByJob()
        XCTAssertTrue(before.isEmpty)
        await restarted.tickCron(now: wake, calendar: utcCalendar)
        let after = try await reopened.latestRunsByJob()
        XCTAssertEqual(after["due"]?.trigger, "missed-cron")
        XCTAssertNil(after["late"])
        await restarted.shutdown()
    }

    func testLogRotationMovesOversizedLogToBackup() async throws {
        let (dir, paths, store, _) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = JobManager(store: store, paths: paths, maxLogBytes: 128)
        let marker = String(repeating: "x", count: 150)
        let job = JobDefinition(name: "rotate", kind: .onLogin, command: ["/bin/echo", marker])
        try await store.addJob(job)
        let log = try paths.logFileURL(forJobName: job.name)
        let first = await manager.handle(.start(name: job.name))
        XCTAssertTrue(first.ok)
        try await eventually { try String(contentsOf: log, encoding: .utf8).contains("exit rotate") }
        let backup = log.appendingPathExtension("1")
        try Data("old".utf8).write(to: backup)
        let second = await manager.handle(.start(name: job.name))
        XCTAssertTrue(second.ok)
        await manager.shutdown()
        XCTAssertTrue(try String(contentsOf: backup, encoding: .utf8).contains(marker))
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
    }
}
