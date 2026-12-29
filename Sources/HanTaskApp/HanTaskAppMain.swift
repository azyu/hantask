import AppKit
import Darwin
import HanTaskCore
import SwiftUI

final class HanTaskAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var activeLock: SingleInstanceLock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.activeLock?.release()
        Self.activeLock = nil
    }
}

@main
struct HanTaskApp: App {
    @NSApplicationDelegateAdaptor(HanTaskAppDelegate.self) private var appDelegate
    @State private var viewModel: DaemonViewModel

    init() {
        let paths = HanTaskPaths()
        do {
            guard let lock = try SingleInstanceLock.tryAcquire(at: paths.guiLockURL) else {
                if let bundleID = Bundle.main.bundleIdentifier {
                    let myPID = Darwin.getpid()
                    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                        .first { $0.processIdentifier != myPID }
                    existing?.activate()
                }
                Darwin.exit(0)
            }
            HanTaskAppDelegate.activeLock = lock
        } catch {
            fputs("[HanTaskApp] 단일 인스턴스 잠금 오류: \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }
        _viewModel = State(initialValue: DaemonViewModel(paths: paths))
    }

    var body: some Scene {
        MenuBarExtra("HanTask", systemImage: viewModel.isConnected ? "clock.badge.checkmark" : "clock.badge.exclamationmark") {
            MenuBarContentView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)

        Window("HanTask 작업 추가", id: "add-job") {
            JobEditorView(viewModel: viewModel, editingJob: nil)
                .frame(minWidth: 460, minHeight: 460)
        }
        .defaultSize(width: 500, height: 540)

        Window("HanTask 작업 편집", id: "edit-job") {
            EditJobWindowView(viewModel: viewModel)
                .frame(minWidth: 460, minHeight: 460)
        }
        .defaultSize(width: 500, height: 560)

        Window("HanTask 로그 및 이력", id: "job-detail") {
            JobDetailView(viewModel: viewModel)
                .frame(minWidth: 560, minHeight: 440)
        }
        .defaultSize(width: 680, height: 520)
    }
}

private struct MenuBarContentView: View {
    @Bindable var viewModel: DaemonViewModel
    @Environment(\.openWindow) private var openWindow

    private var connectionStatusText: String {
        guard viewModel.isConnected else { return "데몬 오프라인" }
        let total = viewModel.jobs.count
        guard total > 0 else { return "연결됨" }
        let running = viewModel.jobs.filter(\.isRunning).count
        return "연결됨 · \(running)/\(total) 실행 중"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(viewModel.isConnected ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text("HanTask")
                    .font(.headline)
                Text(connectionStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button {
                    Task { await viewModel.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("새로고침")

                Button("+ 작업 추가") {
                    openWindow(id: "add-job")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .focusEffectDisabled()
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
                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .center)
            } else if viewModel.jobs.count > 6 {
                ScrollView {
                    jobListStack
                }
                .frame(height: 320)
            } else {
                jobListStack
            }

            Divider()

            HStack(alignment: .center, spacing: 8) {
                Text("GUI를 종료해도 작업은 유지됩니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("GUI 종료 (작업은 계속 유지됨)")
                .accessibilityLabel("GUI 종료")
            }
        }
        .padding(14)
        .frame(width: 420)
        .task {
            viewModel.startPolling()
            await viewModel.refresh()
        }
    }

    private var jobListStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(viewModel.jobs, id: \.job.name) { snapshot in
                JobRowView(
                    snapshot: snapshot,
                    viewModel: viewModel,
                    onInspect: {
                        Task {
                            await viewModel.selectJobForDetails(snapshot.job.name)
                            openWindow(id: "job-detail")
                            NSApp.activate(ignoringOtherApps: true)
                        }
                    },
                    onEdit: {
                        viewModel.editingJob = snapshot.job
                        openWindow(id: "edit-job")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                )
            }
        }
    }
}

private struct JobRowView: View {
    let snapshot: JobStatusSnapshot
    let viewModel: DaemonViewModel
    let onInspect: () -> Void
    let onEdit: () -> Void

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
        if !snapshot.job.enabled {
            return "비활성"
        }
        if snapshot.job.kind == .cron {
            let expr = snapshot.job.cronExpression ?? "-"
            if let next = snapshot.nextRunAt {
                return "\(expr) · 다음 \(next.formatted(date: .omitted, time: .shortened))"
            }
            return expr
        }
        return "대기 · \(snapshot.job.restartPolicy.rawValue)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(snapshot.job.name)
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(kindLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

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
            .frame(minWidth: 44)
            .focusEffectDisabled()

            Button {
                onInspect()
            } label: {
                Image(systemName: "doc.text")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("로그 및 이력 보기")

            Menu {
                Button("편집") {
                    onEdit()
                }
                Button(snapshot.job.enabled ? "비활성화" : "활성화") {
                    Task { await viewModel.toggleEnabled(snapshot) }
                }
                Divider()
                Button("삭제", role: .destructive) {
                    Task { await viewModel.removeJob(snapshot.job.name) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .focusEffectDisabled()
            .help("추가 작업")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct EditJobWindowView: View {
    let viewModel: DaemonViewModel

    var body: some View {
        if let job = viewModel.editingJob {
            JobEditorView(viewModel: viewModel, editingJob: job)
                .id("\(job.name)-\(job.updatedAt.timeIntervalSince1970)")
        } else {
            Text("편집할 작업을 목록에서 선택하세요.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct JobEditorView: View {
    let viewModel: DaemonViewModel
    let editingJob: JobDefinition?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var kind: JobKind
    @State private var cronExpression: String
    @State private var missedPolicy: MissedSchedulePolicy
    @State private var restartPolicy: RestartPolicy
    @State private var commandLine: String
    @State private var workingDirectory: String
    @State private var envText: String
    @State private var enabled: Bool
    @State private var formError: String?

    init(viewModel: DaemonViewModel, editingJob: JobDefinition?) {
        self.viewModel = viewModel
        self.editingJob = editingJob
        if let job = editingJob {
            _name = State(initialValue: job.name)
            _kind = State(initialValue: job.kind)
            _cronExpression = State(initialValue: job.cronExpression ?? "0 3 * * *")
            _missedPolicy = State(initialValue: job.missedSchedulePolicy)
            _restartPolicy = State(initialValue: job.restartPolicy)
            _commandLine = State(initialValue: CommandTokenizer.format(job.command))
            _workingDirectory = State(initialValue: job.workingDirectory ?? "")
            let sortedEnv = job.environment.keys.sorted().map { "\($0)=\(job.environment[$0] ?? "")" }.joined(separator: "\n")
            _envText = State(initialValue: sortedEnv)
            _enabled = State(initialValue: job.enabled)
        } else {
            _name = State(initialValue: "")
            _kind = State(initialValue: .keepAlive)
            _cronExpression = State(initialValue: "0 3 * * *")
            _missedPolicy = State(initialValue: .skip)
            _restartPolicy = State(initialValue: .onFailure)
            _commandLine = State(initialValue: "")
            _workingDirectory = State(initialValue: "")
            _envText = State(initialValue: "")
            _enabled = State(initialValue: true)
        }
    }

    private var isEditing: Bool { editingJob != nil }

    private var cronPreview: (text: String, isError: Bool) {
        let trimmed = cronExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("Cron 표현식을 입력하세요.", true)
        }
        do {
            let expr = try CronExpression(trimmed)
            if let next = expr.nextDate(after: Date()) {
                return (next.formatted(date: .abbreviated, time: .shortened), false)
            }
            return ("향후 4년 내 실행 일정이 없습니다.", true)
        } catch {
            return (error.localizedDescription, true)
        }
    }

    private var canSubmit: Bool {
        !viewModel.isBusy
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !commandLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("기본 정보") {
                    TextField("작업 이름", text: $name, prompt: Text("예: heartbeat, backup-daily"))
                        .textFieldStyle(.roundedBorder)
                        .disabled(isEditing)

                    if isEditing {
                        Toggle("활성화", isOn: $enabled)
                    }

                    Picker("실행 유형", selection: $kind) {
                        Text("상시 실행 (keep-alive)").tag(JobKind.keepAlive)
                        Text("Cron 예약 (cron)").tag(JobKind.cron)
                        Text("로그인 시 1회 (on-login)").tag(JobKind.onLogin)
                    }

                    if kind == .cron {
                        TextField("Cron 표현식", text: $cronExpression, prompt: Text("예: 0 3 * * * 또는 @daily"))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))

                        LabeledContent("다음 실행") {
                            let preview = cronPreview
                            Text(preview.text)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(preview.isError ? Color.red : Color.secondary)
                        }

                        Picker("놓친 예약", selection: $missedPolicy) {
                            Text("건너뛰기 (skip)").tag(MissedSchedulePolicy.skip)
                            Text("1회 보정 실행 (run-once)").tag(MissedSchedulePolicy.runOnce)
                        }
                    }

                    Picker("재시작 정책", selection: $restartPolicy) {
                        Text("안 함 (never)").tag(RestartPolicy.never)
                        Text("실패 시 (on-failure)").tag(RestartPolicy.onFailure)
                        Text("항상 (always)").tag(RestartPolicy.always)
                    }
                }

                Section("실행 설정") {
                    TextField("실행 명령", text: $commandLine, prompt: Text("예: /opt/homebrew/bin/macmon serve --host 127.0.0.1"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))

                    LabeledContent("작업 디렉터리") {
                        HStack(spacing: 6) {
                            TextField("", text: $workingDirectory, prompt: Text("선택 사항"))
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                            Button("선택…") {
                                pickWorkingDirectory()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Section("환경 변수 (선택)") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("한 줄에 하나씩 KEY=VALUE 형식으로 입력하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $envText)
                            .scrollContentBackground(.hidden)
                            .font(.system(.caption, design: .monospaced))
                            .frame(height: 84)
                            .padding(4)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack(spacing: 10) {
                if let formError {
                    Text(formError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if isEditing {
                    Text("실행 중인 keep-alive 작업은 저장 시 자동으로 재시작됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("취소") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(isEditing ? "저장" : "등록") {
                    Task { await submit() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .onChange(of: kind) { oldValue, newValue in
            guard oldValue != newValue else { return }
            restartPolicy = newValue == .keepAlive ? .onFailure : .never
        }
    }

    private func pickWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        if panel.runModal() == .OK, let url = panel.url {
            workingDirectory = url.path
        }
    }

    private func resetForm() {
        name = ""
        kind = .keepAlive
        cronExpression = "0 3 * * *"
        missedPolicy = .skip
        restartPolicy = .onFailure
        commandLine = ""
        workingDirectory = ""
        envText = ""
        enabled = true
        formError = nil
    }

    private func submit() async {
        formError = nil
        do {
            let trimmedName = editingJob?.name ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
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
                enabled: enabled,
                createdAt: editingJob?.createdAt ?? Date(),
                updatedAt: Date()
            )
            let ok: Bool
            if let existing = editingJob {
                ok = await viewModel.updateJob(originalName: existing.name, job: job)
            } else {
                ok = await viewModel.addJob(job)
            }
            if ok {
                if !isEditing {
                    resetForm()
                }
                dismiss()
            } else {
                formError = viewModel.lastError ?? (isEditing ? "저장에 실패했습니다." : "등록에 실패했습니다.")
            }
        } catch {
            formError = error.localizedDescription
        }
    }
}

private struct JobDetailView: View {
    let viewModel: DaemonViewModel
    @Environment(\.openWindow) private var openWindow

    private func statusColor(for status: RunStatus) -> Color {
        switch status {
        case .running: return .green
        case .succeeded: return .blue
        case .failed: return .red
        case .stopped: return .secondary
        }
    }

    private func statusColor(for snapshot: JobStatusSnapshot) -> Color {
        if !snapshot.job.enabled { return .gray }
        if snapshot.isRunning { return .green }
        if snapshot.lastRun?.status == .failed { return .red }
        return .secondary
    }

    private func kindLabel(for kind: JobKind) -> String {
        switch kind {
        case .keepAlive: return "상시"
        case .cron: return "Cron"
        case .onLogin: return "로그인"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let name = viewModel.selectedJobName {
                HStack(spacing: 8) {
                    if let snapshot = viewModel.selectedJob {
                        Circle()
                            .fill(statusColor(for: snapshot))
                            .frame(width: 9, height: 9)
                    }
                    Text(name)
                        .font(.title3.monospaced().bold())
                    if let snapshot = viewModel.selectedJob {
                        Text(kindLabel(for: snapshot.job.kind))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    Spacer()
                    if let snapshot = viewModel.selectedJob {
                        Button("편집") {
                            viewModel.editingJob = snapshot.job
                            openWindow(id: "edit-job")
                            NSApp.activate(ignoringOtherApps: true)
                        }
                        .controlSize(.small)
                        Button(snapshot.isRunning ? "중지" : "시작") {
                            Task {
                                if snapshot.isRunning {
                                    await viewModel.stopJob(name)
                                } else {
                                    await viewModel.startJob(name)
                                }
                                await viewModel.refreshSelectedDetails()
                            }
                        }
                        .controlSize(.small)
                    }
                    Button("새로고침") {
                        Task { await viewModel.refreshSelectedDetails() }
                    }
                    .controlSize(.small)
                }

                if let snapshot = viewModel.selectedJob {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("명령: \(snapshot.job.command.joined(separator: " "))")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        HStack(spacing: 12) {
                            if let cwd = snapshot.job.workingDirectory {
                                Text("디렉터리: \(cwd)")
                            }
                            if let expr = snapshot.job.cronExpression {
                                Text("Cron: \(expr)")
                            }
                            Text("재시작: \(snapshot.job.restartPolicy.rawValue)")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("최근 실행 이력")
                        .font(.headline)

                    if viewModel.selectedRuns.isEmpty {
                        Text("실행 이력이 없습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(viewModel.selectedRuns.enumerated()), id: \.element.id) { index, run in
                                    HStack(spacing: 10) {
                                        Text("#\(run.id)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 34, alignment: .leading)
                                        Text(run.status.rawValue)
                                            .font(.caption2.bold())
                                            .foregroundStyle(statusColor(for: run.status))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(statusColor(for: run.status).opacity(0.14))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                            .frame(minWidth: 68, alignment: .leading)
                                        Text(run.trigger)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        if let code = run.exitCode {
                                            Text("code \(code)")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(run.startedAt.formatted(date: .abbreviated, time: .standard))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    if index < viewModel.selectedRuns.count - 1 {
                                        Divider()
                                    }
                                }
                            }
                        }
                        .frame(height: 150)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("로그 (최근 200줄)")
                            .font(.headline)
                        Spacer()
                        Button("로그 복사") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(viewModel.selectedLogText, forType: .string)
                        }
                        .controlSize(.small)
                        if let logPath = viewModel.selectedJob?.logPath, !logPath.isEmpty {
                            Button("Finder에서 보기") {
                                let url = URL(fileURLWithPath: logPath)
                                if FileManager.default.fileExists(atPath: logPath) {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    ScrollView {
                        Text(viewModel.selectedLogText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            } else {
                Text("메뉴바 목록에서 작업의 로그 아이콘을 선택하세요.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
    }
}
