import AppKit
import HanTaskCore
import SwiftUI

struct SettingsView: View {
    @Bindable var viewModel: DaemonViewModel

    private var cliTargetPath: String {
        DaemonViewModel.resolveCLIExecutableURL()?.path ?? "/Applications/HanTask.app/Contents/MacOS/hantask"
    }

    private var launchAgentURL: URL {
        LaunchAgentConfig.defaultInstallURL()
    }

    private var isLaunchAgentInstalled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    private var statusBadge: (label: String, color: Color) {
        switch viewModel.cliSymlinkStatus {
        case .installed: return ("등록됨", .green)
        case .notInstalled: return ("미등록", .secondary)
        case .pointingElsewhere: return ("다른 경로 연결됨", .orange)
        case .occupiedByRegularFile: return ("일반 파일 충돌", .red)
        }
    }

    private var connectionLabel: (label: String, color: Color) {
        switch viewModel.connectionState {
        case .connected: return ("연결됨", .green)
        case .startingDaemon: return ("시작 중…", .orange)
        case .checking: return ("확인 중…", .secondary)
        case .offline: return ("오프라인", .red)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = viewModel.actionError {
                    SettingsNoticeBanner(message: error, color: .red, symbol: "exclamationmark.triangle.fill", dismiss: viewModel.clearActionError)
                } else if let notice = viewModel.statusNotice {
                    SettingsNoticeBanner(message: notice, color: .green, symbol: "checkmark.circle.fill", dismiss: viewModel.clearStatusNotice)
                }

                cliSection
                daemonSection
            }
            .padding(18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 440, idealWidth: 460, minHeight: 300, idealHeight: 340)
        .onAppear {
            viewModel.refreshCLISymlinkStatus()
        }
    }

    private var cliSection: some View {
        SettingsCard(title: "CLI (hantask)", symbol: "terminal") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("심볼릭 링크 상태")
                        .font(.callout)
                    Spacer()
                    Text(statusBadge.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusBadge.color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(statusBadge.color.opacity(0.12), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 4) {
                    labeledPathRow(title: "링크 경로", path: "~/.local/bin/hantask")
                    labeledPathRow(title: "대상 경로", path: cliTargetPath)
                }

                if case .pointingElsewhere(let current) = viewModel.cliSymlinkStatus {
                    labeledPathRow(title: "현재 연결", path: current)
                }

                if case .occupiedByRegularFile = viewModel.cliSymlinkStatus {
                    Text("~/.local/bin/hantask 위치에 일반 파일이 있어 자동 교체하지 않습니다.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack(spacing: 8) {
                    switch viewModel.cliSymlinkStatus {
                    case .installed:
                        Button("심볼릭 링크 해제") {
                            viewModel.uninstallCLISymlink()
                        }
                        .controlSize(.small)
                    case .pointingElsewhere:
                        Button("심볼릭 링크 업데이트") {
                            viewModel.installCLISymlink()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    case .notInstalled:
                        Button("심볼릭 링크 등록") {
                            viewModel.installCLISymlink()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    case .occupiedByRegularFile:
                        EmptyView()
                    }
                    Button("새로고침") {
                        viewModel.refreshCLISymlinkStatus()
                    }
                    .controlSize(.small)
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
    }

    private var daemonSection: some View {
        SettingsCard(title: "데몬 (hantaskd)", symbol: "gearshape.2") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("연결 상태")
                        .font(.callout)
                    Spacer()
                    Text(connectionLabel.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(connectionLabel.color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(connectionLabel.color.opacity(0.12), in: Capsule())
                }

                HStack {
                    Text("LaunchAgent")
                        .font(.callout)
                    Spacer()
                    Text(isLaunchAgentInstalled ? "등록됨" : "미등록")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isLaunchAgentInstalled ? Color.green : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background((isLaunchAgentInstalled ? Color.green : Color.secondary).opacity(0.12), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 4) {
                    labeledPathRow(title: "데이터 경로", path: viewModel.paths.homeDirectoryURL.path)
                    labeledPathRow(title: "plist 경로", path: launchAgentURL.path)
                }

                HStack(spacing: 8) {
                    Button("데이터 폴더 보기") {
                        let url = viewModel.paths.homeDirectoryURL
                        if FileManager.default.fileExists(atPath: url.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    .controlSize(.small)
                    .disabled(!FileManager.default.fileExists(atPath: viewModel.paths.homeDirectoryURL.path))
                    Spacer()
                }
            }
        }
    }

    private func labeledPathRow(title: String, path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 66, alignment: .leading)
            Text(path)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(path)
        }
    }
}

private struct SettingsCard<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.headline)
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }
}

private struct SettingsNoticeBanner: View {
    let message: String
    let color: Color
    let symbol: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            Text(message)
                .textSelection(.enabled)
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("알림 닫기")
        }
        .font(.caption)
        .foregroundStyle(color)
        .padding(8)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}
