import AppKit
import Darwin
import HanTaskCore
import SwiftUI

final class HanTaskAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static weak var activeViewModel: DaemonViewModel?
    @MainActor static var activeLock: SingleInstanceLock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.activeViewModel?.stopPolling()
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
        let vm = DaemonViewModel(paths: paths)
        HanTaskAppDelegate.activeViewModel = vm
        _viewModel = State(initialValue: vm)
        Task { @MainActor in
            await vm.bootstrap()
        }
    }

    private var menuIcon: String {
        guard viewModel.isConnected else { return "clock.badge.exclamationmark" }
        return viewModel.hasFailedJob ? "exclamationmark.circle" : "clock.badge.checkmark"
    }

    var body: some Scene {
        MenuBarExtra("HanTask", systemImage: menuIcon) {
            MenuBarContentView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)

        Window("새 작업", id: "add-job") {
            JobEditorView(viewModel: viewModel, editingJob: nil)
                .frame(minWidth: 500, idealWidth: 540, minHeight: 500)
        }
        .defaultSize(width: 520, height: 580)

        Window("작업 편집", id: "edit-job") {
            EditJobWindowView(viewModel: viewModel)
                .frame(minWidth: 500, idealWidth: 540, minHeight: 500)
        }
        .defaultSize(width: 520, height: 610)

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

    @State private var pendingDeleteSnapshot: JobStatusSnapshot?

    private var connectionStatusText: String {
        switch viewModel.connectionState {
        case .checking: return "확인 중…"
        case .startingDaemon: return "데몬 시작 중…"
        case .offline: return "데몬 오프라인"
        case .connected:
            let running = viewModel.jobs.filter(\.isRunning).count
            return "연결됨 · \(running)/\(viewModel.jobs.count) 실행 중"
        }
    }

    private func addJob() {
        openWindow(id: "add-job")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(viewModel.isConnected ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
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
                .help("새로고침")
                .accessibilityLabel("작업 목록 새로고침")
                .keyboardShortcut("r")
                .disabled(viewModel.isStartingDaemon || viewModel.connectionState == .checking)

                Button("+ 작업 추가", action: addJob)
                    .keyboardShortcut("n")
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!viewModel.isConnected)
            }

            if viewModel.isNonDefaultHome {
                let home = viewModel.paths.homeDirectoryURL
                Text("격리: \(home.lastPathComponent)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .background(.quaternary, in: Capsule())
                    .help(home.path)
            }
            if let error = viewModel.daemonStartError {
                ErrorBanner(message: error, dismiss: viewModel.clearDaemonStartError)
            } else if let error = viewModel.actionError {
                ErrorBanner(message: error, dismiss: viewModel.clearActionError)
            }

            Divider()

            if viewModel.connectionState == .checking {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("데몬 상태 확인 중…")
                }
                .frame(maxWidth: .infinity, minHeight: 72)
            } else if !viewModel.isConnected {
                VStack(spacing: 10) {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 28, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                    VStack(spacing: 3) {
                        Text("데몬이 실행 중이지 않습니다")
                            .font(.callout.weight(.medium))
                        Text("작업을 관리하려면 hantaskd를 시작하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button(viewModel.isStartingDaemon ? "데몬 시작 중…" : "데몬 시작") {
                        Task { await viewModel.startDaemon() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.isStartingDaemon)
                }
                .frame(maxWidth: .infinity, minHeight: 118, alignment: .center)
            } else if viewModel.jobs.isEmpty {
                VStack {
                    Text("등록된 작업이 없습니다.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("첫 작업 추가", action: addJob)
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ViewThatFits(in: .vertical) {
                    jobListStack.fixedSize(horizontal: false, vertical: true)
                    ScrollView { jobListStack }.frame(height: 340)
                }
                .frame(maxHeight: 340)
            }

            Divider()

            HStack(alignment: .center, spacing: 8) {
                Text("GUI를 종료해도 작업은 유지됩니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("종료") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
                .help("GUI 종료 (작업은 계속 유지됨)")
            }
        }
        .padding(14)
        .frame(width: 420)
        .confirmationDialog(
            "'\(pendingDeleteSnapshot?.job.name ?? "")' 작업을 삭제할까요?",
            isPresented: Binding(
                get: { pendingDeleteSnapshot != nil },
                set: { if !$0 { pendingDeleteSnapshot = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteSnapshot
        ) { snap in
            Button("삭제", role: .destructive) {
                Task { await viewModel.removeJob(snap.job.name) }
            }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("실행 중인 작업은 중지되고 작업 설정과 실행 이력이 영구 삭제됩니다. 로그 파일은 디스크에 유지됩니다.")
        }
    }

    private var jobListStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(viewModel.jobs, id: \.job.name) { snapshot in
                JobRowView(
                    snapshot: snapshot,
                    viewModel: viewModel,
                    onDelete: { pendingDeleteSnapshot = snapshot },
                    onInspect: {
                        openWindow(id: "job-detail")
                        NSApp.activate(ignoringOtherApps: true)
                        Task { await viewModel.selectJobForDetails(snapshot.job.name) }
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
    let onDelete: () -> Void
    let onInspect: () -> Void
    let onEdit: () -> Void

    private var statusColor: Color {
        if !snapshot.job.enabled { return snapshot.isRunning ? .orange : .gray }
        if snapshot.isRunning { return .green }
        if snapshot.lastRun?.status == .failed { return .red }
        return .secondary
    }

    private var subtitle: String {
        if snapshot.isRunning && !snapshot.job.enabled {
            return "실행 중 (비활성)" + (snapshot.pid.map { " · PID \($0)" } ?? "")
        }
        if let pid = snapshot.pid { return "실행 중 · PID \(pid)" }
        if !snapshot.job.enabled { return "비활성화됨" }
        if snapshot.lastRun?.status == .failed {
            if let retry = snapshot.nextRestartAt {
                return "실패 · \(JobDisplayFormatting.formatRestartCountdown(until: retry))"
            }
            if let code = snapshot.lastRun?.exitCode { return "실패 · 코드 \(code)" }
            return "실패"
        }
        if snapshot.job.kind == .cron {
            let expr = snapshot.job.cronExpression ?? "-"
            if let next = snapshot.nextRunAt {
                return "\(expr) · \(JobDisplayFormatting.formatNextRun(next))"
            }
            return expr
        }
        return "대기 · \(JobDisplayFormatting.restartPolicyLabel(snapshot.job.restartPolicy))"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(snapshot.job.name)
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(JobDisplayFormatting.kindShortLabel(snapshot.job.kind))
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

            Button(snapshot.isRunning ? "중지" : (snapshot.job.enabled ? "시작" : "1회 실행")) {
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
            .disabled(viewModel.isJobBusy(snapshot.job.name))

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
            .accessibilityLabel("\(snapshot.job.name) 로그 및 이력 보기")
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
                    onDelete()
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
            .disabled(viewModel.isJobBusy(snapshot.job.name))
            .accessibilityLabel("\(snapshot.job.name) 추가 작업")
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

private struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack {
            Text(message).textSelection(.enabled)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .accessibilityLabel("오류 닫기")
        }
        .font(.caption)
        .foregroundStyle(.red)
        .padding(8)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct JobDetailView: View {
    @State private var autoScrollToBottom = true
    @State private var didCopyLogs = false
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
        if !snapshot.job.enabled { return snapshot.isRunning ? .orange : .gray }
        if snapshot.isRunning { return .green }
        if snapshot.lastRun?.status == .failed { return .red }
        return .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = viewModel.detailError {
                ErrorBanner(message: error, dismiss: viewModel.clearDetailError)
            }
            if let error = viewModel.actionError {
                ErrorBanner(message: error, dismiss: viewModel.clearActionError)
            }
            if let name = viewModel.selectedJobName {
                HStack(spacing: 8) {
                    if let snapshot = viewModel.selectedJob {
                        Circle()
                            .fill(statusColor(for: snapshot))
                            .frame(width: 9, height: 9)
                            .accessibilityHidden(true)
                    }
                    Text(name)
                        .font(.title3.monospaced().bold())
                    if let snapshot = viewModel.selectedJob {
                        Text(JobDisplayFormatting.kindLabel(snapshot.job.kind))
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
                        Button(snapshot.isRunning ? "중지" : (snapshot.job.enabled ? "시작" : "1회 실행")) {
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
                        .disabled(viewModel.isJobBusy(name))
                    }
                    Button("새로고침") {
                        Task { await viewModel.refreshSelectedDetails() }
                    }
                    .controlSize(.small)
                }

                if let snapshot = viewModel.selectedJob {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("명령: \(CommandTokenizer.format(snapshot.job.command))")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        HStack(spacing: 12) {
                            if let cwd = snapshot.job.workingDirectory {
                                Text("디렉터리: \(cwd)")
                            }
                            if let expr = snapshot.job.cronExpression {
                                Text("Cron: \(expr)")
                            }
                            Text("재시작: \(JobDisplayFormatting.restartPolicyLabel(snapshot.job.restartPolicy))")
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

                    if viewModel.isLoadingDetails {
                        ProgressView().controlSize(.small)
                    } else if viewModel.selectedRuns.isEmpty {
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
                                        Text(JobDisplayFormatting.runStatusLabel(run.status))
                                            .font(.caption2.bold())
                                            .foregroundStyle(statusColor(for: run.status))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(statusColor(for: run.status).opacity(0.14))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                            .frame(minWidth: 68, alignment: .leading)
                                        Text(JobDisplayFormatting.triggerLabel(run.trigger))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        if let pid = run.pid {
                                            Text("PID \(String(pid))").font(.caption.monospacedDigit())
                                        }
                                        if let code = run.exitCode {
                                            Text("코드 \(code)")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(JobDisplayFormatting.formatDuration(from: run.startedAt, to: run.finishedAt ?? Date()))
                                            .font(.caption.monospacedDigit())
                                        Text(JobDisplayFormatting.formatNextRun(run.startedAt))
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

                logSection.id(name)
            } else {
                Text("메뉴바 목록에서 작업의 로그 아이콘을 선택하세요.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .onAppear { viewModel.setDetailWindowOpen(true) }
        .onDisappear { viewModel.setDetailWindowOpen(false) }
        .onChange(of: viewModel.selectedJobName) { didCopyLogs = false }
    }

    private var logText: String {
        if case let .content(text, _) = viewModel.selectedLogState { return text }
        return ""
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("로그 (최근 200줄)").font(.headline)
                if case .content(_, true) = viewModel.selectedLogState {
                    Text("(끝부분만 표시됨)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("하단 고정", isOn: $autoScrollToBottom)
                Button(didCopyLogs ? "복사됨" : "로그 복사") {
                    NSPasteboard.general.clearContents()
                    didCopyLogs = NSPasteboard.general.setString(logText, forType: .string)
                }
                .disabled(logText.isEmpty || didCopyLogs)
                .task(id: didCopyLogs) {
                    guard didCopyLogs else { return }
                    do {
                        try await Task.sleep(for: .milliseconds(1500))
                        didCopyLogs = false
                    } catch {}
                }
                if let path = viewModel.selectedJob?.logPath {
                    Button("Finder에서 보기") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                    .disabled(!FileManager.default.fileExists(atPath: path))
                }
            }
            .controlSize(.small)

            Group {
                if viewModel.isLoadingDetails {
                    ProgressView().controlSize(.small)
                } else {
                    switch viewModel.selectedLogState {
                    case .missing: Text("로그 파일이 아직 생성되지 않았습니다.")
                    case .empty: Text("로그가 비어 있습니다.")
                    case .unreadable(let message):
                        Text("로그를 읽을 수 없습니다: \(message)").foregroundStyle(.red)
                    case .content(let text, _):
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(spacing: 0) {
                                    Text(verbatim: text)
                                        .font(.caption.monospaced())
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                        .padding(10)
                                    Color.clear.frame(height: 1).id("log-bottom")
                                }
                            }
                            .onChange(of: text, initial: true) {
                                if autoScrollToBottom { proxy.scrollTo("log-bottom", anchor: .bottom) }
                            }
                            .onChange(of: autoScrollToBottom) {
                                if autoScrollToBottom { proxy.scrollTo("log-bottom", anchor: .bottom) }
                            }
                        }
                    }
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1)))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
