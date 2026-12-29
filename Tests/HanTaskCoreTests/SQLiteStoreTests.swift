import Foundation
import HanTaskCore
import XCTest

final class SQLiteStoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/ht-db-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testJobCRUDAndDuplicateRejection() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(databaseURL: dir.appendingPathComponent("test.sqlite3"))
        let job = JobDefinition(
            name: "sample-job",
            kind: .cron,
            command: ["/bin/echo", "hi"],
            cronExpression: "0 3 * * *",
            workingDirectory: "/tmp",
            environment: ["FOO": "bar", "NUM": "42"],
            restartPolicy: .never,
            enabled: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try await store.addJob(job)

        do {
            try await store.addJob(job)
            XCTFail("Expected duplicate job error")
        } catch let error as HanTaskError {
            XCTAssertEqual(error, .jobAlreadyExists("sample-job"))
        }

        let fetched = try await store.getJob(name: "sample-job")
        XCTAssertEqual(fetched, job)

        let list = try await store.listJobs()
        XCTAssertEqual(list.count, 1)

        let removed = try await store.removeJob(name: "sample-job")
        XCTAssertTrue(removed)
        let afterRemove = try await store.getJob(name: "sample-job")
        XCTAssertNil(afterRemove)
    }

    func testRunHistoryAndOrphanCleanup() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(databaseURL: dir.appendingPathComponent("test.sqlite3"))
        let job = JobDefinition(name: "worker", kind: .keepAlive, command: ["/bin/sleep", "1"])
        try await store.addJob(job)

        let t1 = Date(timeIntervalSince1970: 1_700_000_010)
        let t2 = Date(timeIntervalSince1970: 1_700_000_020)
        let t3 = Date(timeIntervalSince1970: 1_700_000_030)

        let r1 = try await store.recordRunStart(jobName: "worker", pid: 1001, trigger: "manual", startedAt: t1)
        try await store.recordRunFinish(runId: r1, status: .succeeded, exitCode: 0, finishedAt: t2)
        let r2 = try await store.recordRunStart(jobName: "worker", pid: 1002, trigger: "restart", startedAt: t2)

        let recentBefore = try await store.recentRuns(forJobName: "worker", limit: 10)
        XCTAssertEqual(recentBefore.count, 2)
        XCTAssertEqual(recentBefore[0].id, r2)
        XCTAssertEqual(recentBefore[0].status, .running)
        XCTAssertEqual(recentBefore[1].id, r1)
        XCTAssertEqual(recentBefore[1].exitCode, 0)

        try await store.markOrphanedRunsStopped(at: t3)
        let latest = try await store.latestRun(forJobName: "worker")
        XCTAssertEqual(latest?.status, .stopped)
        XCTAssertEqual(latest?.finishedAt, t3)
    }

    func testMissedSchedulePolicyOnLoginAndSetEnabled() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(databaseURL: dir.appendingPathComponent("test.sqlite3"))
        let cronJob = JobDefinition(
            name: "nightly",
            kind: .cron,
            command: ["/bin/echo", "nightly"],
            cronExpression: "0 3 * * *",
            missedSchedulePolicy: .runOnce
        )
        let loginJob = JobDefinition(
            name: "login-init",
            kind: .onLogin,
            command: ["/bin/echo", "login"]
        )
        try await store.addJob(cronJob)
        try await store.addJob(loginJob)

        let fetchedCron = try await store.getJob(name: "nightly")
        XCTAssertEqual(fetchedCron?.missedSchedulePolicy, .runOnce)

        let fetchedLogin = try await store.getJob(name: "login-init")
        XCTAssertEqual(fetchedLogin?.kind, .onLogin)
        XCTAssertEqual(fetchedLogin?.restartPolicy, .never)

        let disabled = try await store.setJobEnabled(name: "nightly", enabled: false)
        XCTAssertEqual(disabled?.enabled, false)

        let enabledAgain = try await store.setJobEnabled(name: "nightly", enabled: true)
        XCTAssertEqual(enabledAgain?.enabled, true)

        let missing = try await store.setJobEnabled(name: "does-not-exist", enabled: false)
        XCTAssertNil(missing)
    }

    func testUpdateJobPreservesCreatedAtAndRuns() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(databaseURL: dir.appendingPathComponent("test.sqlite3"))
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let original = JobDefinition(
            name: "editable",
            kind: .keepAlive,
            command: ["/bin/echo", "v1"],
            workingDirectory: "/tmp",
            environment: ["VER": "1"],
            restartPolicy: .onFailure,
            enabled: true,
            createdAt: createdAt,
            updatedAt: createdAt
        )
        try await store.addJob(original)
        let runId = try await store.recordRunStart(jobName: "editable", pid: 1234, trigger: "keep-alive", startedAt: createdAt)
        try await store.recordRunFinish(runId: runId, status: .stopped, exitCode: 15, finishedAt: createdAt.addingTimeInterval(5))

        let edited = JobDefinition(
            name: "editable",
            kind: .keepAlive,
            command: ["/bin/echo", "v2"],
            workingDirectory: nil,
            environment: ["VER": "2"],
            restartPolicy: .always,
            enabled: true,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            updatedAt: Date()
        )
        let updated = try await store.updateJob(originalName: "editable", job: edited)
        XCTAssertEqual(updated.command, ["/bin/echo", "v2"])
        XCTAssertNil(updated.workingDirectory)
        XCTAssertEqual(updated.environment, ["VER": "2"])
        XCTAssertEqual(updated.restartPolicy, .always)
        XCTAssertEqual(updated.createdAt, createdAt)

        let runs = try await store.recentRuns(forJobName: "editable", limit: 10)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.id, runId)

        let renamed = JobDefinition(name: "renamed", kind: .keepAlive, command: ["/bin/echo", "x"])
        do {
            _ = try await store.updateJob(originalName: "editable", job: renamed)
            XCTFail("Expected rename rejection")
        } catch {
            // Expected.
        }
    }
}
