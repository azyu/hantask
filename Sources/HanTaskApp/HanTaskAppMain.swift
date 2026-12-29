import AppKit
import HanTaskCore
import SwiftUI

final class HanTaskAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

@main
struct HanTaskApp: App {
    @NSApplicationDelegateAdaptor(HanTaskAppDelegate.self) private var appDelegate
    @State private var viewModel = DaemonViewModel()

    var body: some Scene {
        MenuBarExtra("HanTask", systemImage: viewModel.isConnected ? "clock.badge.checkmark" : "clock.badge.exclamationmark") {
            MenuBarContentView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)

        Window("HanTask 작업 추가", id: "add-job") {
            AddJobView(viewModel: viewModel)
        }
        .defaultSize(width: 480, height: 470)

        Window("HanTask 로그 및 이력", id: "job-detail") {
            JobDetailView(viewModel: viewModel)
        }
        .defaultSize(width: 680, height: 520)
    }
}

private struct MenuBarContentView: View {
    @Bindable var viewModel: DaemonViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(viewModel.isConnected ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text("HanTask")
                    .font(.headline)
                Text(viewModel.isConnected ? "연결됨" : "데몬 오프라인")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await viewModel.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("새로고침")

                Button("+ 추가") {
                    openWindow(id: "add-job")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .controlSize(.small)
            }

            if let error = viewModel.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            Divider()

            if viewModel.jobs.isEmpty {
                Text(viewModel.isConnected ? "등록된 작업이 없습니다." : "hantaskd가 실행 중인지 확인하세요.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(viewModel.jobs, id: \.job.name) { snapshot in
                            JobRowView(snapshot: snapshot, viewModel: viewModel) {
                                Task {
                                    await viewModel.selectJobForDetails(snapshot.job.name)
                                    openWindow(id: "job-detail")
                                    NSApp.activate(ignoringOtherApps: true)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }

            Divider()

            HStack(spacing: 8) {
                Text("GUI를 종료해도 hantaskd와 실행 중인 작업은 유지됩니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("GUI 종료") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 400)
        .task {
            viewModel.startPolling()
            await viewModel.refresh()
        }
    }
}

private struct JobRowView: View {
    let snapshot: JobStatusSnapshot
    let viewModel: DaemonViewModel
    let onInspect: () -> Void

    private var statusColor: Color {
        if !snapshot.job.enabled { return .gray }
        if snapshot.isRunning { return .green }
        if snapshot.lastRun?.status == .failed { return .red }
        return .secondary
    }

    private var kindLabel: String {
        switch snapshot.job.kind {
        case .keepAlive: return "상시"
        case .cron: return "Cron"
        case .onLogin: return "로그인"
        }
    }

    private var subtitle: String {
        if let pid = snapshot.pid {
            return "실행 중 · PID \(pid)"
        }
        if snapshot.job.kind == .cron {
            return snapshot.job.cronExpression ?? "-"
        }
        if !snapshot.job.enabled {
            return "비활성"
        }
        return "대기 · \(snapshot.job.restartPolicy.rawValue)"
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snapshot.job.name)
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                    Text(kindLabel)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(snapshot.isRunning ? "중지" : "시작") {
                Task {
                    if snapshot.isRunning {
                        await viewModel.stopJob(snapshot.job.name)
                    } else {
                        await viewModel.startJob(snapshot.job.name)
                    }
                }
            }
            .controlSize(.small)

            Button {
                onInspect()
            } label: {
                Image(systemName: "doc.text")
            }
            .buttonStyle(.borderless)
            .help("로그 및 이력 보기")

            Menu {
                Button(snapshot.job.enabled ? "비활성화" : "활성화") {
                    Task { await viewModel.toggleEnabled(snapshot) }
                }
                Divider()
                Button("삭제", role: .destructive) {
                    Task { await viewModel.removeJob(snapshot.job.name) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 20)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

private struct AddJobView: View {
    let viewModel: DaemonViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind: JobKind = .keepAlive
    @State private var cronExpression = "0 3 * * *"
    @State private var missedPolicy: MissedSchedulePolicy = .skip
    @State private var restartPolicy: RestartPolicy = .onFailure
    @State private var commandLine = ""
    @State private var workingDirectory = ""
    @State private var envText = ""
    @State private var formError: String?

    var body: some View {
        Form {
            TextField("작업 이름", text: $name)
                .textFieldStyle(.roundedBorder)

            Picker("종류", selection: $kind) {
                Text("상시 실행 (keep-alive)").tag(JobKind.keepAlive)
                Text("Cron 예약 (cron)").tag(JobKind.cron)
                Text("로그인 시 1회 (on-login)").tag(JobKind.onLogin)
            }

            if kind == .cron {
                TextField("Cron 표현식", text: $cronExpression)
                    .textFieldStyle(.roundedBorder)
                Picker("놓친 예약 정책", selection: $missedPolicy) {
                    Text("건너뛰기 (skip)").tag(MissedSchedulePolicy.skip)
                    Text("1회 보정 실행 (run-once)").tag(MissedSchedulePolicy.runOnce)
                }
            }

            Picker("재시작 정책", selection: $restartPolicy) {
                Text("안 함 (never)").tag(RestartPolicy.never)
                Text("실패 시 (on-failure)").tag(RestartPolicy.onFailure)
                Text("항상 (always)").tag(RestartPolicy.always)
            }

            TextField("실행 명령 (예: /bin/echo hello)", text: $commandLine)
                .textFieldStyle(.roundedBorder)

            TextField("작업 디렉터리 (선택)", text: $workingDirectory)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 4) {
                Text("환경 변수 (줄마다 KEY=VALUE, 선택)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $envText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 80)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
            }

            if let formError {
                Text(formError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("취소") {
                    dismiss()
                }
                Button("등록") {
                    Task { await submit() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .onChange(of: kind) { _, newValue in
            restartPolicy = newValue == .keepAlive ? .onFailure : .never
        }
    }

    private func submit() async {
        formError = nil
        do {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            try HanTaskPaths.validateJobName(trimmedName)
            let tokens = try CommandTokenizer.tokenize(commandLine)
            guard !tokens.isEmpty else {
                formError = "실행할 명령을 입력하세요."
                return
            }
            if kind == .cron {
                _ = try CronExpression(cronExpression)
            }
            var envDict: [String: String] = [:]
            for rawLine in envText.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
                guard let eq = line.firstIndex(of: "="), eq != line.startIndex else {
                    formError = "환경 변수 형식 오류: \(line) (KEY=VALUE)"
                    return
                }
                let k = String(line[..<eq])
                let v = String(line[line.index(after: eq)...])
                envDict[k] = v
            }
            let cwd = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let job = JobDefinition(
                name: trimmedName,
                kind: kind,
                command: tokens,
                cronExpression: kind == .cron ? cronExpression.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                workingDirectory: cwd.isEmpty ? nil : cwd,
                environment: envDict,
                restartPolicy: restartPolicy,
                missedSchedulePolicy: kind == .cron ? missedPolicy : .skip,
                enabled: true
            )
            let ok = await viewModel.addJob(job)
            if ok {
                dismiss()
            } else {
                formError = viewModel.lastError ?? "등록에 실패했습니다."
            }
        } catch {
            formError = error.localizedDescription
        }
    }
}

private struct JobDetailView: View {
    let viewModel: DaemonViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let name = viewModel.selectedJobName {
                HStack {
                    Text(name)
                        .font(.title3.monospaced().bold())
                    Spacer()
                    Button("새로고침") {
                        Task { await viewModel.refreshSelectedDetails() }
                    }
                    .controlSize(.small)
                }

                if let snapshot = viewModel.selectedJob {
                    Text("명령: \(snapshot.job.command.joined(separator: " "))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text("최근 실행 이력")
                    .font(.headline)

                if viewModel.selectedRuns.isEmpty {
                    Text("실행 이력이 없습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    List(viewModel.selectedRuns, id: \.id) { run in
                        HStack {
                            Text("#\(run.id)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(run.status.rawValue)
                                .font(.caption.bold())
                            Text(run.trigger)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let code = run.exitCode {
                                Text("code \(code)")
                                    .font(.caption.monospaced())
                            }
                            Text(run.startedAt.formatted(date: .abbreviated, time: .standard))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(height: 150)
                }

                Text("로그 (최근 200줄)")
                    .font(.headline)

                ScrollView {
                    Text(viewModel.selectedLogText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .background(Color.black.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Text("메뉴바 목록에서 작업의 로그 아이콘을 선택하세요.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
    }
}
