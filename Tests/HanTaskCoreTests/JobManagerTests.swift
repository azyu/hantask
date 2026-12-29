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
            missedSchedulePolicy: .skip
        )
        let runOnceJob = JobDefinition(
            name: "missed-run",
            kind: .cron,
            command: ["/bin/echo", "run"],
            cronExpression: "0 3 * * *",
            missedSchedulePolicy: .runOnce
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
}
