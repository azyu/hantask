import AppKit
import Darwin
import HanTaskCore
import Observation
import SwiftUI

@MainActor
final class AppWindowCoordinator {
    private let viewModel: DaemonViewModel
    private let closePopover: () -> Void

    private var addJobWindow: NSWindow?
    private var editJobWindow: NSWindow?
    private var detailWindow: NSWindow?
    private var settingsWindow: NSWindow?

    init(viewModel: DaemonViewModel, closePopover: @escaping () -> Void) {
        self.viewModel = viewModel
        self.closePopover = closePopover
    }

    func showAddJob() {
        closePopover()
        if let window = addJobWindow {
            present(window)
            return
        }
        let window = makeWindow(
            title: "새 작업",
            size: NSSize(width: 520, height: 580),
            minSize: NSSize(width: 500, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            rootView: JobEditorView(viewModel: viewModel, editingJob: nil, onClose: { [weak self] in
                self?.addJobWindow?.close()
            })
        )
        addJobWindow = window
        present(window)
    }

    func showEditJob(_ job: JobDefinition) {
        viewModel.editingJob = job
        closePopover()
        if let window = editJobWindow {
            present(window)
            return
        }
        let window = makeWindow(
            title: "작업 편집",
            size: NSSize(width: 520, height: 610),
            minSize: NSSize(width: 500, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            rootView: EditJobWindowView(viewModel: viewModel, onClose: { [weak self] in
                self?.editJobWindow?.close()
            })
        )
        editJobWindow = window
        present(window)
    }

    func showJobDetail(jobName: String) {
        closePopover()
        if let window = detailWindow {
            present(window)
        } else {
            let window = makeWindow(
                title: "HanTask 로그 및 이력",
                size: NSSize(width: 680, height: 520),
                minSize: NSSize(width: 560, height: 440),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                rootView: JobDetailView(viewModel: viewModel, onEdit: { [weak self] job in
                    self?.showEditJob(job)
                })
            )
            detailWindow = window
            present(window)
        }
        Task { await viewModel.selectJobForDetails(jobName) }
    }

    func showSettings() {
        closePopover()
        if let window = settingsWindow {
            viewModel.refreshCLISymlinkStatus()
            present(window)
            return
        }
        let window = makeWindow(
            title: "HanTask 설정",
            size: NSSize(width: 460, height: 340),
            minSize: NSSize(width: 440, height: 300),
            styleMask: [.titled, .closable],
            rootView: SettingsView(viewModel: viewModel)
        )
        settingsWindow = window
        present(window)
    }

    private func makeWindow<Content: View>(
        title: String,
        size: NSSize,
        minSize: NSSize,
        styleMask: NSWindow.StyleMask,
        rootView: Content
    ) -> NSWindow {
        let controller = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = styleMask
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        window.contentMinSize = minSize
        window.center()
        return window
    }

    private func present(_ window: NSWindow) {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
final class HanTaskAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static weak var activeViewModel: DaemonViewModel?
    static var activeLock: SingleInstanceLock?

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var windowCoordinator: AppWindowCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard let viewModel = Self.activeViewModel else { return }

        let coordinator = AppWindowCoordinator(
            viewModel: viewModel,
            closePopover: { [weak self] in
                self?.popover?.performClose(nil)
            }
        )
        windowCoordinator = coordinator

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let contentController = NSHostingController(
            rootView: MenuBarContentView(
                viewModel: viewModel,
                onAddJob: { [weak coordinator] in coordinator?.showAddJob() },
                onEditJob: { [weak coordinator] job in coordinator?.showEditJob(job) },
                onInspectJob: { [weak coordinator] name in coordinator?.showJobDetail(jobName: name) },
                onOpenSettings: { [weak coordinator] in coordinator?.showSettings() }
            )
        )
        contentController.sizingOptions = .preferredContentSize
        popover.contentViewController = contentController
        self.popover = popover

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "HanTask"
        }
        self.statusItem = statusItem

        observeStatusIcon(viewModel: viewModel)
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.activeViewModel?.stopPolling()
        Self.activeLock?.release()
        Self.activeLock = nil
    }

    @MainActor
    private func observeStatusIcon(viewModel: DaemonViewModel) {
        let iconName = withObservationTracking {
            guard viewModel.isConnected else { return "clock.badge.exclamationmark" }
            return viewModel.hasFailedJob ? "exclamationmark.circle" : "clock.badge.checkmark"
        } onChange: { [weak self, weak viewModel] in
            Task { @MainActor in
                guard let self, let viewModel else { return }
                self.observeStatusIcon(viewModel: viewModel)
            }
        }
        if let image = NSImage(systemSymbolName: iconName, accessibilityDescription: "HanTask") {
            image.isTemplate = true
            statusItem?.button?.image = image
        }
    }

    @MainActor
    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && (event?.modifierFlags.contains(.control) ?? false))

        if isRightClick {
            popover?.performClose(nil)
            let menu = makeContextMenu()
            menu.delegate = self
            statusItem?.menu = menu
            sender.performClick(nil)
            return
        }

        guard let popover else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            if let viewModel = Self.activeViewModel {
                viewModel.refreshCLISymlinkStatus()
                Task { await viewModel.refresh() }
            }
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @MainActor
    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()

        let settingsItem = NSMenuItem(
            title: "설정…",
            action: #selector(openSettingsFromMenu),
            keyEquivalent: ","
        )
        settingsItem.target = self
        settingsItem.keyEquivalentModifierMask = [.command]
        if let image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "설정") {
            image.isTemplate = true
            settingsItem.image = image
        }
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "종료",
            action: #selector(quitFromMenu),
            keyEquivalent: "q"
        )
        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]
        if let image = NSImage(systemSymbolName: "power", accessibilityDescription: "종료") {
            image.isTemplate = true
            quitItem.image = image
        }
        menu.addItem(quitItem)

        return menu
    }

    @MainActor
    func menuDidClose(_ menu: NSMenu) {
        statusItem?.menu = nil
    }

    @MainActor
    @objc private func openSettingsFromMenu() {
        windowCoordinator?.showSettings()
    }

    @MainActor
    @objc private func quitFromMenu() {
        NSApplication.shared.terminate(nil)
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

    var body: some Scene {
        Settings {
            SettingsView(viewModel: viewModel)
        }
    }
}

private struct MenuBarContentView: View {
    @Bindable var viewModel: DaemonViewModel
    let onAddJob: () -> Void
    let onEditJob: (JobDefinition) -> Void
    let onInspectJob: (String) -> Void
    let onOpenSettings: () -> Void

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
        onAddJob()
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
            } else if let notice = viewModel.statusNotice {
                NoticeBanner(message: notice, dismiss: viewModel.clearStatusNotice)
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
            } else if viewModel.jobs.count > 6 {
                ScrollView { jobListStack }.frame(height: 320)
            } else {
                jobListStack
            }

            Divider()

            HStack(alignment: .center, spacing: 8) {
                Text("GUI를 종료해도 작업은 유지됩니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(",", modifiers: .command)
                .help("설정 (⌘,)")
                .accessibilityLabel("설정")

                Button("종료") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
                .keyboardShortcut("q", modifiers: .command)
                .help("GUI 종료 (⌘Q · 작업은 계속 유지됨)")
            }
        }
        .padding(14)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { viewModel.refreshCLISymlinkStatus() }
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
                        onInspectJob(snapshot.job.name)
                    },
                    onEdit: {
                        onEditJob(snapshot.job)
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
    let onClose: () -> Void

    var body: some View {
        if let job = viewModel.editingJob {
            JobEditorView(viewModel: viewModel, editingJob: job, onClose: onClose)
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

private struct NoticeBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .accessibilityHidden(true)
            Text(message).textSelection(.enabled)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .accessibilityLabel("알림 닫기")
        }
        .font(.caption)
        .foregroundStyle(.green)
        .padding(8)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct JobDetailView: View {
    @State private var autoScrollToBottom = true
    @State private var didCopyLogs = false
    let viewModel: DaemonViewModel
    let onEdit: (JobDefinition) -> Void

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
                            onEdit(snapshot.job)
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
