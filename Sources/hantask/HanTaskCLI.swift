import ArgumentParser
import Darwin
import Foundation
import HanTaskCore

extension RestartPolicy: ExpressibleByArgument {}
extension MissedSchedulePolicy: ExpressibleByArgument {}

struct GlobalOptions: ParsableArguments {
    @Option(name: .long, help: "HanTask 데이터 디렉터리 경로 (기본값: HANTASK_HOME 또는 ~/Library/Application Support/HanTask)")
    var home: String?

    func makeClient() -> UnixSocketClient {
        let homeURL = home.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        let paths = HanTaskPaths(homeDirectory: homeURL)
        return UnixSocketClient(socketURL: paths.socketURL)
    }
}

private func sendOrExit(_ request: IPCRequest, options: GlobalOptions) -> IPCResponse {
    do {
        let response = try options.makeClient().send(request)
        if !response.ok {
            let msg = response.error ?? "알 수 없는 오류"
            fputs("오류: \(msg)\n", stderr)
            Darwin.exit(1)
        }
        return response
    } catch {
        fputs("오류: \(error.localizedDescription)\n", stderr)
        Darwin.exit(1)
    }
}

private func formatDate(_ date: Date?) -> String {
    guard let date else { return "-" }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter.string(from: date)
}

@main
struct HanTaskCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hantask",
        abstract: "HanTask 단일 데몬(hantaskd) CLI",
        subcommands: [
            Ping.self,
            List.self,
            Add.self,
            Edit.self,
            Start.self,
            Stop.self,
            Remove.self,
            History.self,
            Logs.self,
            Enable.self,
            Disable.self,
            AgentPlist.self,
            DaemonStop.self,
        ]
    )
}

extension HanTaskCLI {
    struct Ping: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "hantaskd 연결 상태를 확인합니다.")
        @OptionGroup var globals: GlobalOptions

        mutating func run() async throws {
            let response = sendOrExit(.ping, options: globals)
            print(response.message ?? "pong")
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "등록된 작업과 상태를 목록으로 표시합니다.")
        @OptionGroup var globals: GlobalOptions

        mutating func run() async throws {
            let response = sendOrExit(.list, options: globals)
            let jobs = response.jobs ?? []
            if jobs.isEmpty {
                print("등록된 작업이 없습니다.")
                return
            }

            let headers = ["NAME", "KIND", "STATUS", "PID", "SCHEDULE/POLICY", "LAST/NEXT"]
            let rows: [[String]] = jobs.map { snap in
                let status: String
                if !snap.job.enabled {
                    status = "disabled"
                } else if snap.isRunning {
                    status = "running"
                } else if let last = snap.lastRun {
                    status = last.status.rawValue
                } else {
                    status = "idle"
                }

                let pidStr = snap.pid.map(String.init) ?? "-"
                let schedule: String
                if snap.job.kind == .cron {
                    schedule = snap.job.cronExpression ?? "-"
                } else {
                    schedule = "restart:\(snap.job.restartPolicy.rawValue)"
                }
                let timeInfo: String
                if let next = snap.nextRunAt {
                    timeInfo = "next \(formatDate(next))"
                } else if let last = snap.lastRun {
                    timeInfo = "last \(formatDate(last.startedAt))"
                } else {
                    timeInfo = "-"
                }
                return [snap.job.name, snap.job.kind.rawValue, status, pidStr, schedule, timeInfo]
            }

            var widths = headers.map(\.count)
            for row in rows {
                for (i, col) in row.enumerated() {
                    widths[i] = max(widths[i], col.count)
                }
            }

            func formatRow(_ cols: [String]) -> String {
                cols.enumerated().map { idx, text in
                    if idx == cols.count - 1 { return text }
                    return text.padding(toLength: widths[idx], withPad: " ", startingAt: 0)
                }.joined(separator: "  ")
            }

            print(formatRow(headers))
            for row in rows {
                print(formatRow(row))
            }
        }
    }

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "새 작업을 등록합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "고유 작업 이름")
        var name: String

        @Flag(name: .long, help: "장기 실행 작업으로 등록")
        var keepAlive = false

        @Flag(name: .long, help: "로그인(데몬 시작) 시 1회 실행 작업으로 등록")
        var onLogin = false

        @Option(name: .long, help: "cron 예약 표현식 (예: \"0 3 * * *\")")
        var cron: String?

        @Option(name: .long, help: "잠자기 중 놓친 cron 예약 처리 (skip, run-once)")
        var missed: MissedSchedulePolicy = .skip

        @Option(name: .long, help: "작업 디렉터리 경로")
        var cwd: String?

        @Option(name: .long, help: "환경 변수 (KEY=VALUE, 여러 번 지정 가능)")
        var env: [String] = []

        @Option(name: .long, help: "재시작 정책 (never, on-failure, always)")
        var restart: RestartPolicy?

        @Flag(name: .long, help: "비활성 상태로 등록")
        var disabled = false

        @Argument(parsing: .postTerminator, help: "실행할 명령 (`--` 뒤에 작성)")
        var command: [String] = []

        mutating func run() async throws {
            let modeCount = (keepAlive ? 1 : 0) + (cron != nil ? 1 : 0) + (onLogin ? 1 : 0)
            guard modeCount == 1 else {
                fputs("오류: --keep-alive, --cron, --on-login 중 정확히 하나를 지정해야 합니다.\n", stderr)
                Darwin.exit(1)
            }

            var cleanedCommand = command
            if cleanedCommand.first == "--" {
                cleanedCommand.removeFirst()
            }
            guard !cleanedCommand.isEmpty else {
                fputs("오류: 실행할 명령을 지정하세요. 예: hantask add demo --keep-alive -- /bin/sh -c 'sleep 10'\n", stderr)
                Darwin.exit(1)
            }

            var envDict: [String: String] = [:]
            for entry in env {
                guard let eq = entry.firstIndex(of: "="), eq != entry.startIndex else {
                    fputs("오류: \(HanTaskError.invalidEnvironmentEntry(entry).localizedDescription)\n", stderr)
                    Darwin.exit(1)
                }
                let key = String(entry[..<eq])
                let value = String(entry[entry.index(after: eq)...])
                envDict[key] = value
            }

            let kind: JobKind
            if keepAlive {
                kind = .keepAlive
            } else if onLogin {
                kind = .onLogin
            } else {
                kind = .cron
            }
            let job = JobDefinition(
                name: name,
                kind: kind,
                command: cleanedCommand,
                cronExpression: cron,
                workingDirectory: cwd,
                environment: envDict,
                restartPolicy: restart,
                missedSchedulePolicy: missed,
                enabled: !disabled
            )
            let response = sendOrExit(.add(job), options: globals)
            print(response.message ?? "등록 완료")
        }
    }

    struct Edit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "기존 작업 설정을 편집합니다(작업 이름 유지).")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "편집할 작업 이름")
        var name: String

        @Flag(name: .long, help: "장기 실행 작업으로 변경")
        var keepAlive = false

        @Flag(name: .long, help: "로그인(데몬 시작) 시 1회 실행 작업으로 변경")
        var onLogin = false

        @Option(name: .long, help: "cron 예약 표현식 (예: \"0 3 * * *\")")
        var cron: String?

        @Option(name: .long, help: "잠자기 중 놓친 cron 예약 처리 (skip, run-once)")
        var missed: MissedSchedulePolicy?

        @Option(name: .long, help: "작업 디렉터리 경로")
        var cwd: String?

        @Flag(name: .long, help: "작업 디렉터리 설정 제거")
        var clearCwd = false

        @Option(name: .long, help: "환경 변수 전체 교체 (KEY=VALUE, 여러 번 지정 가능)")
        var env: [String] = []

        @Flag(name: .long, help: "환경 변수 전체 제거")
        var clearEnv = false

        @Option(name: .long, help: "재시작 정책 (never, on-failure, always)")
        var restart: RestartPolicy?

        @Flag(name: .long, help: "활성 상태로 변경")
        var enabled = false

        @Flag(name: .long, help: "비활성 상태로 변경")
        var disabled = false

        @Argument(parsing: .postTerminator, help: "새 실행 명령 (`--` 뒤에 작성, 생략 시 유지)")
        var command: [String] = []

        mutating func run() async throws {
            let modeCount = (keepAlive ? 1 : 0) + (cron != nil ? 1 : 0) + (onLogin ? 1 : 0)
            guard modeCount <= 1 else {
                fputs("오류: --keep-alive, --cron, --on-login 중 최대 하나만 지정할 수 있습니다.\n", stderr)
                Darwin.exit(1)
            }
            guard !(enabled && disabled) else {
                fputs("오류: --enabled와 --disabled를 함께 지정할 수 없습니다.\n", stderr)
                Darwin.exit(1)
            }
            guard !(cwd != nil && clearCwd) else {
                fputs("오류: --cwd와 --clear-cwd를 함께 지정할 수 없습니다.\n", stderr)
                Darwin.exit(1)
            }
            guard !(!env.isEmpty && clearEnv) else {
                fputs("오류: --env와 --clear-env를 함께 지정할 수 없습니다.\n", stderr)
                Darwin.exit(1)
            }

            let listResponse = sendOrExit(.list, options: globals)
            guard let existing = (listResponse.jobs ?? []).first(where: { $0.job.name == name })?.job else {
                fputs("오류: \(HanTaskError.jobNotFound(name).localizedDescription)\n", stderr)
                Darwin.exit(1)
            }

            let newKind: JobKind
            let newCron: String?
            if keepAlive {
                newKind = .keepAlive
                newCron = nil
            } else if onLogin {
                newKind = .onLogin
                newCron = nil
            } else if let cron {
                newKind = .cron
                newCron = cron
            } else {
                newKind = existing.kind
                newCron = existing.cronExpression
            }

            var cleanedCommand = command
            if cleanedCommand.first == "--" {
                cleanedCommand.removeFirst()
            }
            let newCommand = cleanedCommand.isEmpty ? existing.command : cleanedCommand

            let newCwd: String?
            if clearCwd {
                newCwd = nil
            } else if let cwd {
                newCwd = cwd
            } else {
                newCwd = existing.workingDirectory
            }

            let newEnv: [String: String]
            if clearEnv {
                newEnv = [:]
            } else if !env.isEmpty {
                var envDict: [String: String] = [:]
                for entry in env {
                    guard let eq = entry.firstIndex(of: "="), eq != entry.startIndex else {
                        fputs("오류: \(HanTaskError.invalidEnvironmentEntry(entry).localizedDescription)\n", stderr)
                        Darwin.exit(1)
                    }
                    envDict[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
                }
                newEnv = envDict
            } else {
                newEnv = existing.environment
            }

            let newEnabled: Bool
            if enabled {
                newEnabled = true
            } else if disabled {
                newEnabled = false
            } else {
                newEnabled = existing.enabled
            }

            let updated = JobDefinition(
                name: existing.name,
                kind: newKind,
                command: newCommand,
                cronExpression: newCron,
                workingDirectory: newCwd,
                environment: newEnv,
                restartPolicy: restart ?? existing.restartPolicy,
                missedSchedulePolicy: missed ?? existing.missedSchedulePolicy,
                enabled: newEnabled,
                createdAt: existing.createdAt,
                updatedAt: Date()
            )
            let response = sendOrExit(.update(originalName: existing.name, job: updated), options: globals)
            print(response.message ?? "수정 완료")
        }
    }

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "작업을 수동으로 시작합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        mutating func run() async throws {
            let response = sendOrExit(.start(name: name), options: globals)
            print(response.message ?? "시작 완료")
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "실행 중인 작업을 중지합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        mutating func run() async throws {
            let response = sendOrExit(.stop(name: name), options: globals)
            print(response.message ?? "중지 완료")
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "작업을 중지하고 삭제합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        mutating func run() async throws {
            let response = sendOrExit(.remove(name: name), options: globals)
            print(response.message ?? "삭제 완료")
        }
    }

    struct History: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "작업의 실행 이력을 조회합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        @Option(name: .long, help: "표시할 최대 이력 건수")
        var limit: Int = 20

        mutating func run() async throws {
            let response = sendOrExit(.history(name: name, limit: limit), options: globals)
            let runs = response.runs ?? []
            if runs.isEmpty {
                print("실행 이력이 없습니다: \(name)")
                return
            }

            print("ID    STATUS     PID      CODE  TRIGGER        STARTED              FINISHED")
            for run in runs {
                let idStr = String(run.id).padding(toLength: 4, withPad: " ", startingAt: 0)
                let statusStr = run.status.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                let pidStr = (run.pid.map(String.init) ?? "-").padding(toLength: 7, withPad: " ", startingAt: 0)
                let codeStr = (run.exitCode.map(String.init) ?? "-").padding(toLength: 4, withPad: " ", startingAt: 0)
                let triggerStr = run.trigger.padding(toLength: 13, withPad: " ", startingAt: 0)
                let started = formatDate(run.startedAt)
                let finished = formatDate(run.finishedAt)
                print("\(idStr)  \(statusStr)  \(pidStr)  \(codeStr)  \(triggerStr)  \(started)  \(finished)")
            }
        }
    }

    struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "작업 로그를 출력하거나 실시간으로 추적합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        @Option(name: [.customShort("n"), .long], help: "마지막 N줄만 표시")
        var lines: Int = 50

        @Flag(name: [.short, .long], help: "새 로그를 실시간으로 추적")
        var follow = false

        mutating func run() async throws {
            let response = sendOrExit(.logPath(name: name), options: globals)
            guard let path = response.logPath else {
                fputs("오류: 로그 경로를 받지 못했습니다.\n", stderr)
                Darwin.exit(1)
            }

            let url = URL(fileURLWithPath: path)
            var offset: UInt64 = 0

            if FileManager.default.fileExists(atPath: path) {
                let data = (try? Data(contentsOf: url)) ?? Data()
                offset = UInt64(data.count)
                if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                    let tail = Self.tailLines(of: text, count: max(0, lines))
                    if !tail.isEmpty {
                        FileHandle.standardOutput.write(Data(tail.utf8))
                        if !tail.hasSuffix("\n") {
                            FileHandle.standardOutput.write(Data("\n".utf8))
                        }
                    }
                }
            } else if !follow {
                print("로그 파일이 아직 없습니다: \(path)")
                return
            }

            guard follow else { return }

            while true {
                try await Task.sleep(for: .milliseconds(200))
                guard FileManager.default.fileExists(atPath: path) else { continue }
                guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
                do {
                    let end = try handle.seekToEnd()
                    if end < offset {
                        // Log file was truncated or rotated.
                        offset = 0
                    }
                    if end > offset {
                        try handle.seek(toOffset: offset)
                        let chunk = try handle.readToEnd() ?? Data()
                        offset += UInt64(chunk.count)
                        if !chunk.isEmpty {
                            FileHandle.standardOutput.write(chunk)
                        }
                    }
                    try handle.close()
                } catch {
                    try? handle.close()
                }
            }
        }

        private static func tailLines(of text: String, count: Int) -> String {
            guard count > 0 else { return "" }
            let split = text.split(separator: "\n", omittingEmptySubsequences: false)
            let trimmed: [Substring]
            if split.last == "" {
                trimmed = Array(split.dropLast())
            } else {
                trimmed = Array(split)
            }
            return trimmed.suffix(count).joined(separator: "\n") + (text.hasSuffix("\n") ? "\n" : "")
        }
    }

    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "작업을 활성화합니다(keep-alive는 즉시 시작).")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        mutating func run() async throws {
            let response = sendOrExit(.setEnabled(name: name, enabled: true), options: globals)
            print(response.message ?? "활성화 완료")
        }
    }

    struct Disable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "작업을 비활성화하고 실행 중이면 중지합니다.")
        @OptionGroup var globals: GlobalOptions

        @Argument(help: "작업 이름")
        var name: String

        mutating func run() async throws {
            let response = sendOrExit(.setEnabled(name: name, enabled: false), options: globals)
            print(response.message ?? "비활성화 완료")
        }
    }

    struct AgentPlist: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "agent-plist",
            abstract: "단일 LaunchAgent plist XML을 표준 출력으로 생성합니다(등록하지 않음)."
        )
        @OptionGroup var globals: GlobalOptions

        @Option(name: .long, help: "LaunchAgent 레이블")
        var label: String = "io.github.azyu.HanTask"

        @Option(name: .long, help: "hantaskd 실행 파일 경로")
        var daemonPath: String = "/Applications/HanTask.app/Contents/MacOS/hantaskd"

        @Flag(name: .long, help: "현재 HANTASK_HOME/--home 경로를 ProgramArguments에 포함")
        var includeHome = false

        mutating func run() async throws {
            let homeURL = globals.home.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            let paths = HanTaskPaths(homeDirectory: homeURL)
            let logsDir = paths.logsDirectoryURL.path
            let config = LaunchAgentConfig(
                label: label,
                daemonExecutablePath: daemonPath,
                homeDirectory: includeHome ? paths.homeDirectoryURL.path : nil,
                standardOutPath: "\(logsDir)/hantaskd.stdout.log",
                standardErrorPath: "\(logsDir)/hantaskd.stderr.log"
            )
            let xml = try config.renderXML()
            print(xml, terminator: "")
        }
    }

    struct DaemonStop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "daemon-stop",
            abstract: "실행 중인 hantaskd 데몬을 정상 종료합니다."
        )
        @OptionGroup var globals: GlobalOptions

        mutating func run() async throws {
            let response = sendOrExit(.shutdown, options: globals)
            print(response.message ?? "종료 요청 전송 완료")
        }
    }
}
