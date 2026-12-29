import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public actor SQLiteStore {
    private nonisolated(unsafe) var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(databaseURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw HanTaskError.databaseError(msg)
        }
        self.db = opened
        try Self.exec(opened, sql: """
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;

            CREATE TABLE IF NOT EXISTS jobs (
                name TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                command_json TEXT NOT NULL,
                cron_expression TEXT,
                working_directory TEXT,
                environment_json TEXT NOT NULL,
                restart_policy TEXT NOT NULL,
                missed_schedule_policy TEXT NOT NULL DEFAULT 'skip',
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS job_runs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                job_name TEXT NOT NULL REFERENCES jobs(name) ON DELETE CASCADE,
                pid INTEGER,
                status TEXT NOT NULL,
                started_at REAL NOT NULL,
                finished_at REAL,
                exit_code INTEGER,
                trigger TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_job_runs_job_started
                ON job_runs(job_name, started_at DESC, id DESC);
            """)
        try Self.ensureMissedScheduleColumn(opened)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func addJob(_ job: JobDefinition) throws {
        let db = try requireDB()
        let commandJSON = try encodeString(job.command)
        let envJSON = try encodeString(job.environment)

        let sql = """
            INSERT INTO jobs (
                name, kind, command_json, cron_expression, working_directory,
                environment_json, restart_policy, missed_schedule_policy, enabled, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: job.name)
        bindText(stmt, index: 2, value: job.kind.rawValue)
        bindText(stmt, index: 3, value: commandJSON)
        bindOptionalText(stmt, index: 4, value: job.cronExpression)
        bindOptionalText(stmt, index: 5, value: job.workingDirectory)
        bindText(stmt, index: 6, value: envJSON)
        bindText(stmt, index: 7, value: job.restartPolicy.rawValue)
        bindText(stmt, index: 8, value: job.missedSchedulePolicy.rawValue)
        sqlite3_bind_int(stmt, 9, job.enabled ? 1 : 0)
        sqlite3_bind_double(stmt, 10, job.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 11, job.updatedAt.timeIntervalSince1970)

        let rc = sqlite3_step(stmt)
        if rc == SQLITE_CONSTRAINT {
            throw HanTaskError.jobAlreadyExists(job.name)
        }
        guard rc == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func removeJob(name: String) throws -> Bool {
        let db = try requireDB()
        let stmt = try prepare(db, sql: "DELETE FROM jobs WHERE name = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: name)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_changes(db) > 0
    }

    public func updateJob(originalName: String, job: JobDefinition) throws -> JobDefinition {
        let db = try requireDB()
        guard let existing = try getJob(name: originalName) else {
            throw HanTaskError.jobNotFound(originalName)
        }
        guard job.name == originalName else {
            throw HanTaskError.ipcError("작업 이름은 편집할 수 없습니다. 이름을 바꾸려면 새 작업을 추가하세요.")
        }

        let updatedAt = Date()
        let commandJSON = try encodeString(job.command)
        let envJSON = try encodeString(job.environment)
        let sql = """
            UPDATE jobs
            SET kind = ?, command_json = ?, cron_expression = ?, working_directory = ?,
                environment_json = ?, restart_policy = ?, missed_schedule_policy = ?,
                enabled = ?, updated_at = ?
            WHERE name = ?;
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: job.kind.rawValue)
        bindText(stmt, index: 2, value: commandJSON)
        bindOptionalText(stmt, index: 3, value: job.cronExpression)
        bindOptionalText(stmt, index: 4, value: job.workingDirectory)
        bindText(stmt, index: 5, value: envJSON)
        bindText(stmt, index: 6, value: job.restartPolicy.rawValue)
        bindText(stmt, index: 7, value: job.missedSchedulePolicy.rawValue)
        sqlite3_bind_int(stmt, 8, job.enabled ? 1 : 0)
        sqlite3_bind_double(stmt, 9, updatedAt.timeIntervalSince1970)
        bindText(stmt, index: 10, value: originalName)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError(db)
        }

        return JobDefinition(
            name: originalName,
            kind: job.kind,
            command: job.command,
            cronExpression: job.cronExpression,
            workingDirectory: job.workingDirectory,
            environment: job.environment,
            restartPolicy: job.restartPolicy,
            missedSchedulePolicy: job.missedSchedulePolicy,
            enabled: job.enabled,
            createdAt: existing.createdAt,
            updatedAt: updatedAt
        )
    }

    public func setJobEnabled(name: String, enabled: Bool, updatedAt: Date = Date()) throws -> JobDefinition? {
        let db = try requireDB()
        let stmt = try prepare(db, sql: "UPDATE jobs SET enabled = ?, updated_at = ? WHERE name = ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, enabled ? 1 : 0)
        sqlite3_bind_double(stmt, 2, updatedAt.timeIntervalSince1970)
        bindText(stmt, index: 3, value: name)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            return nil
        }
        return try getJob(name: name)
    }

    public func getJob(name: String) throws -> JobDefinition? {
        let db = try requireDB()
        let sql = """
            SELECT name, kind, command_json, cron_expression, working_directory,
                   environment_json, restart_policy, missed_schedule_policy, enabled, created_at, updated_at
            FROM jobs
            WHERE name = ?;
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: name)

        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return try decodeJob(stmt)
        } else if rc == SQLITE_DONE {
            return nil
        } else {
            throw lastError(db)
        }
    }

    public func listJobs() throws -> [JobDefinition] {
        let db = try requireDB()
        let sql = """
            SELECT name, kind, command_json, cron_expression, working_directory,
                   environment_json, restart_policy, missed_schedule_policy, enabled, created_at, updated_at
            FROM jobs
            ORDER BY name ASC;
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        var jobs: [JobDefinition] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                jobs.append(try decodeJob(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw lastError(db)
            }
        }
        return jobs
    }

    public func recordRunStart(jobName: String, pid: Int32?, trigger: String, startedAt: Date = Date()) throws -> Int64 {
        let db = try requireDB()
        let sql = """
            INSERT INTO job_runs (job_name, pid, status, started_at, trigger)
            VALUES (?, ?, ?, ?, ?);
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: jobName)
        if let pid {
            sqlite3_bind_int(stmt, 2, pid)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        bindText(stmt, index: 3, value: RunStatus.running.rawValue)
        sqlite3_bind_double(stmt, 4, startedAt.timeIntervalSince1970)
        bindText(stmt, index: 5, value: trigger)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    public func recordRunFinish(runId: Int64, status: RunStatus, exitCode: Int32?, finishedAt: Date = Date()) throws {
        let db = try requireDB()
        let sql = """
            UPDATE job_runs
            SET status = ?, finished_at = ?, exit_code = ?
            WHERE id = ?;
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: status.rawValue)
        sqlite3_bind_double(stmt, 2, finishedAt.timeIntervalSince1970)
        if let exitCode {
            sqlite3_bind_int(stmt, 3, exitCode)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_int64(stmt, 4, runId)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func latestRun(forJobName jobName: String) throws -> JobRun? {
        try recentRuns(forJobName: jobName, limit: 1).first
    }

    public func recentRuns(forJobName jobName: String, limit: Int = 20) throws -> [JobRun] {
        let db = try requireDB()
        let boundedLimit = max(1, min(limit, 500))
        let sql = """
            SELECT id, job_name, pid, status, started_at, finished_at, exit_code, trigger
            FROM job_runs
            WHERE job_name = ?
            ORDER BY started_at DESC, id DESC
            LIMIT ?;
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: jobName)
        sqlite3_bind_int(stmt, 2, Int32(boundedLimit))

        var runs: [JobRun] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                runs.append(try decodeRun(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw lastError(db)
            }
        }
        return runs
    }

    public func markOrphanedRunsStopped(at date: Date = Date()) throws {
        let db = try requireDB()
        let sql = """
            UPDATE job_runs
            SET status = ?, finished_at = ?
            WHERE status = ?;
            """
        let stmt = try prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, index: 1, value: RunStatus.stopped.rawValue)
        sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970)
        bindText(stmt, index: 3, value: RunStatus.running.rawValue)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    // MARK: - Helpers

    private func requireDB() throws -> OpaquePointer {
        guard let db else {
            throw HanTaskError.databaseError("데이터베이스 연결이 닫혔습니다.")
        }
        return db
    }

    private static func ensureMissedScheduleColumn(_ db: OpaquePointer) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(jobs);", -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw HanTaskError.databaseError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(prepared) }

        var hasColumn = false
        while sqlite3_step(prepared) == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(prepared, 1),
               String(cString: namePtr) == "missed_schedule_policy" {
                hasColumn = true
                break
            }
        }
        if !hasColumn {
            try exec(db, sql: "ALTER TABLE jobs ADD COLUMN missed_schedule_policy TEXT NOT NULL DEFAULT 'skip';")
        }
    }

    private static func exec(_ db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            throw HanTaskError.databaseError(message)
        }
    }

    private func prepare(_ db: OpaquePointer, sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw lastError(db)
        }
        return prepared
    }

    private func lastError(_ db: OpaquePointer) -> HanTaskError {
        .databaseError(String(cString: sqlite3_errmsg(db)))
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value {
            bindText(stmt, index: index, value: value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private func encodeString<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        guard let str = String(data: data, encoding: .utf8) else {
            throw HanTaskError.databaseError("JSON UTF-8 인코딩에 실패했습니다.")
        }
        return str
    }

    private func decodeJSON<T: Decodable>(_ string: String, as type: T.Type) throws -> T {
        guard let data = string.data(using: .utf8) else {
            throw HanTaskError.databaseError("JSON UTF-8 디코딩에 실패했습니다.")
        }
        return try decoder.decode(type, from: data)
    }

    private func decodeJob(_ stmt: OpaquePointer) throws -> JobDefinition {
        guard let name = columnText(stmt, index: 0),
              let kindRaw = columnText(stmt, index: 1),
              let kind = JobKind(rawValue: kindRaw),
              let commandJSON = columnText(stmt, index: 2),
              let envJSON = columnText(stmt, index: 5),
              let restartRaw = columnText(stmt, index: 6),
              let restartPolicy = RestartPolicy(rawValue: restartRaw)
        else {
            throw HanTaskError.databaseError("손상된 job 레코드입니다.")
        }

        let cronExpression = columnText(stmt, index: 3)
        let workingDirectory = columnText(stmt, index: 4)
        let missedRaw = columnText(stmt, index: 7) ?? MissedSchedulePolicy.skip.rawValue
        let missedSchedulePolicy = MissedSchedulePolicy(rawValue: missedRaw) ?? .skip
        let enabled = sqlite3_column_int(stmt, 8) != 0
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10))
        let command = try decodeJSON(commandJSON, as: [String].self)
        let environment = try decodeJSON(envJSON, as: [String: String].self)

        return JobDefinition(
            name: name,
            kind: kind,
            command: command,
            cronExpression: cronExpression,
            workingDirectory: workingDirectory,
            environment: environment,
            restartPolicy: restartPolicy,
            missedSchedulePolicy: missedSchedulePolicy,
            enabled: enabled,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private func decodeRun(_ stmt: OpaquePointer) throws -> JobRun {
        guard let jobName = columnText(stmt, index: 1),
              let statusRaw = columnText(stmt, index: 3),
              let status = RunStatus(rawValue: statusRaw),
              let trigger = columnText(stmt, index: 7)
        else {
            throw HanTaskError.databaseError("손상된 job_runs 레코드입니다.")
        }

        let id = sqlite3_column_int64(stmt, 0)
        let pid: Int32? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_int(stmt, 2)
        let startedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
        let finishedAt: Date? = sqlite3_column_type(stmt, 5) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
        let exitCode: Int32? = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_int(stmt, 6)

        return JobRun(
            id: id,
            jobName: jobName,
            pid: pid,
            status: status,
            startedAt: startedAt,
            finishedAt: finishedAt,
            exitCode: exitCode,
            trigger: trigger
        )
    }
}
