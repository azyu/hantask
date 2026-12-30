import Foundation
import HanTaskCore
import Observation

@MainActor
@Observable
final class DaemonViewModel {
    enum ConnectionState: Equatable {
        case checking, startingDaemon, connected, offline
    }

    var connectionState: ConnectionState = .checking
    var isConnected: Bool { connectionState == .connected }
    var isStartingDaemon: Bool { connectionState == .startingDaemon }
    var isNonDefaultHome: Bool {
        paths.homeDirectoryURL.standardizedFileURL.path != HanTaskPaths(environment: [:]).homeDirectoryURL.standardizedFileURL.path
    }
    var hasFailedJob: Bool {
        jobs.contains { $0.job.enabled && !$0.isRunning && $0.lastRun?.status == .failed }
    }

    var jobs: [JobStatusSnapshot] = []
    var daemonStartError: String?
    var actionError: String?
    var detailError: String?
    var statusNotice: String?
    var cliSymlinkStatus: CLISymlinkStatus = .notInstalled
    var selectedJobName: String?
    var editingJob: JobDefinition?
    var selectedRuns: [JobRun] = []
    var selectedLogState: LogTailResult = .empty
    var isDetailWindowOpen = false
    var isLoadingDetails = false
    private var detailRequestID: UUID?
    var busyJobs: Set<String> = []
    var isSubmittingForm = false

    func clearDaemonStartError() { daemonStartError = nil }
    func clearActionError() { actionError = nil }
    func clearDetailError() { detailError = nil }
    func clearStatusNotice() { statusNotice = nil }
    func isJobBusy(_ name: String) -> Bool { busyJobs.contains(name) }

    let cliSymlinkURL: URL = CLISymlinkManager.defaultLinkURL

    func setDetailWindowOpen(_ open: Bool) {
        isDetailWindowOpen = open
        if !open {
            detailRequestID = nil
            isLoadingDetails = false
        }
    }

    let paths: HanTaskPaths
    private let client: UnixSocketClient
    private var pollingTask: Task<Void, Never>?
    private var hasAttemptedAutoStart = false

    init(paths: HanTaskPaths = HanTaskPaths()) {
        self.paths = paths
        self.client = UnixSocketClient(socketURL: paths.socketURL)
        refreshCLISymlinkStatus()
    }

    var selectedJob: JobStatusSnapshot? {
        guard let selectedJobName else { return nil }
        return jobs.first { $0.job.name == selectedJobName }
    }

    func bootstrap() async {
        refreshCLISymlinkStatus()
        if await refresh(), !hasAttemptedAutoStart {
            hasAttemptedAutoStart = true
            await startDaemon()
        }
        startPolling()
    }

    func refreshCLISymlinkStatus() {
        guard let cliURL = Self.resolveCLIExecutableURL() else {
            cliSymlinkStatus = .notInstalled
            return
        }
        cliSymlinkStatus = CLISymlinkManager.status(linkURL: cliSymlinkURL, expectedTargetURL: cliURL)
    }

    func installCLISymlink() {
        actionError = nil
        statusNotice = nil
        guard let cliURL = Self.resolveCLIExecutableURL() else {
            actionError = "hantask 실행 파일을 찾을 수 없습니다."
            return
        }
        do {
            try CLISymlinkManager.install(targetURL: cliURL, linkURL: cliSymlinkURL)
            refreshCLISymlinkStatus()
            statusNotice = "CLI 심볼릭 링크를 등록했습니다 (~/.local/bin/hantask)."
        } catch {
            refreshCLISymlinkStatus()
            actionError = error.localizedDescription
        }
    }

    func uninstallCLISymlink() {
        actionError = nil
        statusNotice = nil
        guard let cliURL = Self.resolveCLIExecutableURL() else {
            actionError = "hantask 실행 파일을 찾을 수 없습니다."
            return
        }
        do {
            try CLISymlinkManager.uninstall(targetURL: cliURL, linkURL: cliSymlinkURL)
            refreshCLISymlinkStatus()
            statusNotice = "CLI 심볼릭 링크를 해제했습니다."
        } catch {
            refreshCLISymlinkStatus()
            actionError = error.localizedDescription
        }
    }

    func startDaemon() async {
        guard !isStartingDaemon, !isConnected else { return }
        connectionState = .startingDaemon
        defer { if isStartingDaemon { connectionState = .offline } }
        daemonStartError = nil

        guard let daemonURL = Self.resolveDaemonExecutableURL() else {
            daemonStartError = "hantaskd 실행 파일을 찾을 수 없습니다."
            return
        }

        let paths = self.paths
        let client = self.client
        let stderrLogURL = paths.logsDirectoryURL.appendingPathComponent("hantaskd.stderr.log")

        let outcome = await Task.detached(priority: .userInitiated) { () -> DaemonStartOutcome in
            do {
                try paths.ensureDirectoriesExist()
                let stdoutURL = paths.logsDirectoryURL.appendingPathComponent("hantaskd.stdout.log")
                let stdoutHandle = try Self.openAppendHandle(at: stdoutURL)
                let stderrHandle: FileHandle
                do {
                    stderrHandle = try Self.openAppendHandle(at: stderrLogURL)
                } catch {
                    try? stdoutHandle.close()
                    throw error
                }

                let process = Process()
                process.executableURL = daemonURL
                process.arguments = ["--home", paths.homeDirectoryURL.path]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdoutHandle
                process.standardError = stderrHandle

                do {
                    try process.run()
                } catch {
                    try? stdoutHandle.close()
                    try? stderrHandle.close()
                    throw error
                }
                // Release parent handles so daemon continues logging after GUI terminates.
                try? stdoutHandle.close()
                try? stderrHandle.close()

                for _ in 0..<15 {
                    if let resp = try? client.send(.ping), resp.ok {
                        return .started
                    }
                    if !process.isRunning && process.terminationStatus != 0 {
                        if let resp = try? client.send(.ping), resp.ok {
                            return .started
                        }
                        return .exited(process.terminationStatus)
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
                return .timedOut
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value

        switch outcome {
        case .started:
            connectionState = .connected
            await refresh()
        case .exited(let code):
            daemonStartError = "hantaskd 시작에 실패했습니다 (종료 코드 \(code)). 로그: \(stderrLogURL.path)"
        case .timedOut:
            daemonStartError = "hantaskd 응답 대기 시간이 초과되었습니다."
        case .failed(let message):
            daemonStartError = "hantaskd 시작 오류: \(message)"
        }
    }

    func startPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch { break }
                guard let self else { break }
                await refresh()
                if isDetailWindowOpen && selectedJobName != nil {
                    await refreshSelectedDetails()
                }
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    @discardableResult
    func refresh() async -> Bool {
        guard !isStartingDaemon else { return false }
        let client = self.client
        do {
            let response = try await Task.detached(priority: .userInitiated) {
                try client.send(.list)
            }.value
            connectionState = .connected
            if response.ok {
                jobs = response.jobs ?? []
                daemonStartError = nil
            } else {
                actionError = response.error ?? "작업 목록 조회에 실패했습니다."
            }
        } catch HanTaskError.daemonNotRunning {
            connectionState = .offline
            jobs = []
            // The client maps even permission failures from connect() to daemonNotRunning.
            var info = stat()
            return lstat(paths.socketURL.path, &info) != 0 && errno == ENOENT
        } catch {
            connectionState = .offline
            if actionError == nil { actionError = error.localizedDescription }
        }
        return false
    }

    func addJob(_ job: JobDefinition) async -> Bool {
        guard !isSubmittingForm else { return false }
        isSubmittingForm = true
        defer { isSubmittingForm = false }
        return await perform(.add(job))
    }

    func updateJob(originalName: String, job: JobDefinition) async -> Bool {
        guard !isSubmittingForm else { return false }
        isSubmittingForm = true
        defer { isSubmittingForm = false }
        let ok = await perform(.update(originalName: originalName, job: job))
        if ok && editingJob?.name == originalName {
            editingJob = jobs.first { $0.job.name == originalName }?.job ?? job
        }
        if ok && isDetailWindowOpen && selectedJobName == originalName {
            await refreshSelectedDetails()
        }
        return ok
    }

    func startJob(_ name: String) async {
        guard busyJobs.insert(name).inserted else { return }
        defer { busyJobs.remove(name) }
        _ = await perform(.start(name: name))
    }

    func stopJob(_ name: String) async {
        guard busyJobs.insert(name).inserted else { return }
        defer { busyJobs.remove(name) }
        _ = await perform(.stop(name: name))
    }

    func toggleEnabled(_ snapshot: JobStatusSnapshot) async {
        let name = snapshot.job.name
        guard busyJobs.insert(name).inserted else { return }
        defer { busyJobs.remove(name) }
        _ = await perform(.setEnabled(name: snapshot.job.name, enabled: !snapshot.job.enabled))
    }

    func removeJob(_ name: String) async {
        guard busyJobs.insert(name).inserted else { return }
        defer { busyJobs.remove(name) }
        let ok = await perform(.remove(name: name))
        guard ok else { return }
        if editingJob?.name == name { editingJob = nil }
        if selectedJobName == name {
            selectedJobName = nil
            selectedRuns = []
            selectedLogState = .empty
            detailRequestID = nil
            isLoadingDetails = false
            detailError = nil
        }
    }

    func selectJobForDetails(_ name: String) async {
        selectedRuns = []
        selectedLogState = .empty
        detailError = nil
        isLoadingDetails = true
        selectedJobName = name
        await refreshSelectedDetails()
    }

    func refreshSelectedDetails() async {
        guard let name = selectedJobName else { return }
        let requestID = UUID()
        detailRequestID = requestID
        let client = self.client
        do {
            let (history, log, tail) = try await Task.detached(priority: .userInitiated) {
                let history = try client.send(.history(name: name, limit: 30))
                let log = try client.send(.logPath(name: name))
                let tail = log.ok ? log.logPath.map {
                    LogTailReader.readTail(at: URL(fileURLWithPath: $0), maxLines: 200)
                } : nil
                return (history, log, tail)
            }.value
            guard selectedJobName == name, detailRequestID == requestID else { return }
            if history.ok {
                selectedRuns = history.runs ?? []
            } else {
                detailError = history.error ?? "실행 이력을 불러오지 못했습니다."
            }
            if let tail {
                selectedLogState = tail
            } else {
                detailError = log.error ?? "로그 경로를 가져오지 못했습니다."
            }
        } catch {
            guard selectedJobName == name, detailRequestID == requestID else { return }
            detailError = error.localizedDescription
        }
        isLoadingDetails = false
    }

    private func perform(_ request: IPCRequest) async -> Bool {
        actionError = nil
        let client = self.client
        do {
            let response = try await Task.detached(priority: .userInitiated) {
                try client.send(request)
            }.value
            if response.ok {
                connectionState = .connected
                await refresh()
                return true
            } else {
                actionError = response.error ?? "요청 처리에 실패했습니다."
                return false
            }
        } catch {
            connectionState = .offline
            actionError = error.localizedDescription
            return false
        }
    }

    private enum DaemonStartOutcome: Sendable {
        case started
        case exited(Int32)
        case timedOut
        case failed(String)
    }

    private nonisolated static func resolveDaemonExecutableURL() -> URL? {
        resolveSiblingExecutableURL(named: "hantaskd")
    }

    nonisolated static func resolveCLIExecutableURL() -> URL? {
        resolveSiblingExecutableURL(named: "hantask")
    }

    private nonisolated static func resolveSiblingExecutableURL(named name: String) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let bundleExec = Bundle.main.executableURL {
            candidates.append(bundleExec.deletingLastPathComponent().appendingPathComponent(name))
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let arg0URL = URL(fileURLWithPath: arg0).standardizedFileURL
            candidates.append(arg0URL.deletingLastPathComponent().appendingPathComponent(name))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/HanTask.app/Contents/MacOS/\(name)"))

        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private nonisolated static func openAppendHandle(at url: URL) throws -> FileHandle {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        _ = try handle.seekToEnd()
        return handle
    }
}
