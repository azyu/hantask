import Foundation
import HanTaskCore
import Observation

@MainActor
@Observable
final class DaemonViewModel {
    var isConnected = false
    var jobs: [JobStatusSnapshot] = []
    var lastError: String?
    var selectedJobName: String?
    var editingJob: JobDefinition?
    var selectedRuns: [JobRun] = []
    var selectedLogText: String = ""
    var isBusy = false

    let paths: HanTaskPaths
    private let client: UnixSocketClient
    private var pollingTask: Task<Void, Never>?

    init(paths: HanTaskPaths = HanTaskPaths()) {
        self.paths = paths
        self.client = UnixSocketClient(socketURL: paths.socketURL)
    }

    var selectedJob: JobStatusSnapshot? {
        guard let selectedJobName else { return nil }
        return jobs.first { $0.job.name == selectedJobName }
    }

    func startPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                if self?.selectedJobName != nil {
                    await self?.refreshSelectedDetails()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func refresh() async {
        let client = self.client
        do {
            let response = try await Task.detached(priority: .userInitiated) {
                try client.send(.list)
            }.value
            if response.ok {
                isConnected = true
                jobs = response.jobs ?? []
                lastError = nil
            } else {
                isConnected = true
                lastError = response.error ?? "작업 목록 조회에 실패했습니다."
            }
        } catch {
            isConnected = false
            lastError = error.localizedDescription
        }
    }

    func addJob(_ job: JobDefinition) async -> Bool {
        await perform(.add(job))
    }

    func updateJob(originalName: String, job: JobDefinition) async -> Bool {
        let ok = await perform(.update(originalName: originalName, job: job))
        if ok && selectedJobName == originalName {
            await refreshSelectedDetails()
        }
        return ok
    }

    func startJob(_ name: String) async {
        _ = await perform(.start(name: name))
    }

    func stopJob(_ name: String) async {
        _ = await perform(.stop(name: name))
    }

    func toggleEnabled(_ snapshot: JobStatusSnapshot) async {
        _ = await perform(.setEnabled(name: snapshot.job.name, enabled: !snapshot.job.enabled))
    }

    func removeJob(_ name: String) async {
        let ok = await perform(.remove(name: name))
        if ok && selectedJobName == name {
            selectedJobName = nil
            selectedRuns = []
            selectedLogText = ""
        }
    }

    func selectJobForDetails(_ name: String) async {
        selectedJobName = name
        await refreshSelectedDetails()
    }

    func refreshSelectedDetails() async {
        guard let name = selectedJobName else { return }
        let client = self.client
        do {
            let (historyResp, logResp) = try await Task.detached(priority: .userInitiated) {
                let h = try client.send(.history(name: name, limit: 30))
                let l = try client.send(.logPath(name: name))
                return (h, l)
            }.value

            if historyResp.ok {
                selectedRuns = historyResp.runs ?? []
            }
            if logResp.ok, let logPath = logResp.logPath {
                let text = await Task.detached(priority: .utility) {
                    Self.readTail(path: logPath, maxLines: 200)
                }.value
                selectedLogText = text
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func perform(_ request: IPCRequest) async -> Bool {
        isBusy = true
        defer { isBusy = false }
        let client = self.client
        do {
            let response = try await Task.detached(priority: .userInitiated) {
                try client.send(request)
            }.value
            if response.ok {
                lastError = nil
                isConnected = true
                await refresh()
                return true
            } else {
                lastError = response.error ?? "요청 처리에 실패했습니다."
                return false
            }
        } catch {
            isConnected = false
            lastError = error.localizedDescription
            return false
        }
    }

    private nonisolated static func readTail(path: String, maxLines: Int) -> String {
        guard FileManager.default.fileExists(atPath: path) else {
            return "(로그 파일이 아직 없습니다)"
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let content = String(data: data, encoding: .utf8)
        else {
            return "(로그 파일을 읽을 수 없습니다)"
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.last == "" ? Array(lines.dropLast()) : Array(lines)
        if trimmed.isEmpty {
            return "(로그가 비어 있습니다)"
        }
        return trimmed.suffix(maxLines).joined(separator: "\n")
    }
}
