import AppKit
import HanTaskCore
import SwiftUI

private struct EnvVarItem: Identifiable, Equatable, Sendable {
    let id = UUID()
    var key: String
    var value: String
}

private struct CronPreset: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let expression: String

    init(label: String, expression: String) {
        self.id = expression
        self.label = label
        self.expression = expression
    }

    static let defaults: [CronPreset] = [
        CronPreset(label: "매시간", expression: "0 * * * *"),
        CronPreset(label: "매일 03:00", expression: "0 3 * * *"),
        CronPreset(label: "평일 09:00", expression: "0 9 * * 1-5"),
        CronPreset(label: "매주 월 09:00", expression: "0 9 * * 1"),
        CronPreset(label: "매월 1일", expression: "0 0 1 * *"),
    ]
}

private enum CronSummaryFormatter {
    private static let weekdayNames = ["일", "월", "화", "수", "목", "금", "토"]

    static func summarize(_ raw: String, parsed: CronExpression) -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fields = normalized.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)

        if normalized == "@hourly" || normalized == "0 * * * *" {
            return "매시 정각"
        }
        if normalized == "@daily" || normalized == "@midnight" || normalized == "0 0 * * *" {
            return "매일 00:00"
        }
        if normalized == "@weekly" || normalized == "0 0 * * 0" {
            return "매주 일요일 00:00"
        }
        if normalized == "@monthly" || normalized == "0 0 1 * *" {
            return "매월 1일 00:00"
        }
        if normalized == "@yearly" || normalized == "@annually" || normalized == "0 0 1 1 *" {
            return "매년 1월 1일 00:00"
        }

        if fields.count == 5,
           fields[0].hasPrefix("*/"),
           let step = Int(fields[0].dropFirst(2)),
           step > 0,
           fields[1] == "*",
           fields[2] == "*",
           fields[3] == "*",
           fields[4] == "*" {
            if 60 % step == 0 { return "매 \(step)분마다" }
            return "매시 " + parsed.minutes.sorted().map { String(format: "%02d분", $0) }.joined(separator: ", ")
        }

        let isAllMonths = parsed.months.count == 12
        let hasSingleTime = parsed.hours.count == 1 && parsed.minutes.count == 1

        if isAllMonths, hasSingleTime, let hour = parsed.hours.first, let minute = parsed.minutes.first {
            let timeText = formattedTime(hour: hour, minute: minute)
            if parsed.isDayOfMonthWildcard && parsed.isDayOfWeekWildcard {
                return "매일 \(timeText)"
            }
            if parsed.isDayOfMonthWildcard && parsed.daysOfWeek == Set(1...5) {
                return "평일 \(timeText)"
            }
            if parsed.isDayOfMonthWildcard && parsed.daysOfWeek.count == 1, let dow = parsed.daysOfWeek.first {
                let name = (0..<weekdayNames.count).contains(dow) ? weekdayNames[dow] : "\(dow)"
                return "매주 \(name)요일 \(timeText)"
            }
            if parsed.isDayOfWeekWildcard && parsed.daysOfMonth.count == 1, let day = parsed.daysOfMonth.first {
                return "매월 \(day)일 \(timeText)"
            }
        }

        return "사용자 지정 Cron 일정"
    }

    static func nextRuns(for expr: CronExpression, count: Int = 2, after now: Date = Date()) -> [Date] {
        var results: [Date] = []
        var cursor = now
        for _ in 0..<count {
            guard let next = expr.nextDate(after: cursor) else { break }
            results.append(next)
            cursor = next
        }
        return results
    }

    private static func formattedTime(hour: Int, minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }
}

private struct EditorCard<Content: View>: View {
    let title: String
    var accessory: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let accessory {
                    Text(accessory)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

private struct SubtleInputSurface: ViewModifier {
    let isFocused: Bool
    let isError: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(borderColor, lineWidth: isFocused ? 1.5 : 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var borderColor: Color {
        if isError {
            return Color.red.opacity(0.8)
        }
        if isFocused {
            return Color.accentColor.opacity(0.85)
        }
        return Color(nsColor: .separatorColor).opacity(0.7)
    }
}

private extension View {
    func subtleInputSurface(isFocused: Bool, isError: Bool = false) -> some View {
        modifier(SubtleInputSurface(isFocused: isFocused, isError: isError))
    }
}

struct JobEditorView: View {
    let viewModel: DaemonViewModel
    let editingJob: JobDefinition?
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private enum Field: Hashable {
        case name
        case command
        case cron
        case workingDirectory
    }

    @FocusState private var focusedField: Field?

    @State private var name: String
    @State private var kind: JobKind
    @State private var cronExpression: String
    @State private var missedPolicy: MissedSchedulePolicy
    @State private var restartPolicy: RestartPolicy
    @State private var commandLine: String
    @State private var workingDirectory: String
    @State private var envItems: [EnvVarItem]
    @State private var enabled: Bool
    @State private var showAdvanced: Bool
    @State private var hasCustomizedRestartPolicy: Bool
    @State private var confirmDiscard = false
    @State private var formError: String?

    init(viewModel: DaemonViewModel, editingJob: JobDefinition?, onClose: (() -> Void)? = nil) {
        self.viewModel = viewModel
        self.editingJob = editingJob
        self.onClose = onClose
        if let job = editingJob {
            let sortedEnv = job.environment.keys.sorted().map {
                EnvVarItem(key: $0, value: job.environment[$0] ?? "")
            }
            let defaultRestart = JobDefinition.defaultRestartPolicy(for: job.kind)
            _hasCustomizedRestartPolicy = State(initialValue: job.restartPolicy != defaultRestart)
            _name = State(initialValue: job.name)
            _kind = State(initialValue: job.kind)
            _cronExpression = State(initialValue: job.cronExpression ?? "0 3 * * *")
            _missedPolicy = State(initialValue: job.missedSchedulePolicy)
            _restartPolicy = State(initialValue: job.restartPolicy)
            _commandLine = State(initialValue: CommandTokenizer.format(job.command))
            _workingDirectory = State(initialValue: job.workingDirectory ?? "")
            _envItems = State(initialValue: sortedEnv)
            _enabled = State(initialValue: job.enabled)
            _showAdvanced = State(initialValue: !sortedEnv.isEmpty || job.restartPolicy != defaultRestart)
        } else {
            _name = State(initialValue: "")
            _kind = State(initialValue: .keepAlive)
            _cronExpression = State(initialValue: "0 3 * * *")
            _missedPolicy = State(initialValue: .skip)
            _restartPolicy = State(initialValue: JobDefinition.defaultRestartPolicy(for: .keepAlive))
            _hasCustomizedRestartPolicy = State(initialValue: false)
            _commandLine = State(initialValue: "")
            _workingDirectory = State(initialValue: "")
            _envItems = State(initialValue: [])
            _enabled = State(initialValue: true)
            _showAdvanced = State(initialValue: false)
        }
    }

    private var isEditing: Bool { editingJob != nil }

    private var kindSymbol: String {
        switch kind {
        case .keepAlive: return "infinity"
        case .cron: return "calendar.badge.clock"
        case .onLogin: return "person.crop.circle.badge.checkmark"
        }
    }

    private var kindSubtitle: String {
        switch kind {
        case .keepAlive: return "데몬이 프로세스를 상시 실행하고 상태를 감시합니다."
        case .cron: return "지정한 Cron 일정에 맞춰 작업을 자동으로 실행합니다."
        case .onLogin: return "데몬이 시작될 때 작업을 1회 실행합니다."
        }
    }

    private var nameValidationError: String? {
        guard !isEditing else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            try HanTaskPaths.validateJobName(trimmed)
            return nil
        } catch {
            return "영문·숫자로 시작하고 영문·숫자·._-만 최대 64자까지 사용할 수 있습니다."
        }
    }

    private var hasShellSyntax: Bool {
        var quote: Character?
        var escaped = false
        var ampersand = false
        for ch in commandLine {
            let previousAmpersand = ampersand
            ampersand = false
            if escaped {
                escaped = false
            } else if ch == "\\" && quote != "'" {
                escaped = true
            } else if let current = quote {
                if ch == current { quote = nil }
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch == "&" {
                if previousAmpersand { return true }
                ampersand = true
            } else if "|><$".contains(ch) {
                return true
            }
        }
        return false
    }

    private var commandFeedback: (text: String, isError: Bool)? {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let tokens = try CommandTokenizer.tokenize(trimmed)
            guard let executable = tokens.first else { return nil }
            let baseName = URL(fileURLWithPath: executable).lastPathComponent
            if !tokens.starts(with: ["/bin/sh", "-c"]), hasShellSyntax {
                return ("셸 문법은 직접 해석되지 않습니다. 필요하면 /bin/sh -c '...'를 사용하세요.", false)
            }
            let argCount = tokens.count - 1
            if argCount == 0 {
                return ("실행 파일: \(baseName)", false)
            }
            return ("실행 파일: \(baseName) · 인자 \(argCount)개", false)
        } catch {
            return (error.localizedDescription, true)
        }
    }

    private var cronAnalysis: (summary: String, nextRuns: [Date], error: String?) {
        let trimmed = cronExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("", [], "Cron 표현식을 입력하세요.")
        }
        do {
            let parsed = try CronExpression(trimmed)
            let summary = CronSummaryFormatter.summarize(trimmed, parsed: parsed)
            let nextRuns = CronSummaryFormatter.nextRuns(for: parsed, count: 2)
            if nextRuns.isEmpty {
                return (summary, [], "향후 4년 내 실행 일정이 없습니다.")
            }
            return (summary, nextRuns, nil)
        } catch {
            return ("", [], error.localizedDescription)
        }
    }

    private var restartPolicyDescription: String {
        switch restartPolicy {
        case .never: return "프로세스가 종료되면 다시 시작하지 않습니다."
        case .onFailure: return "비정상 종료(0 이외 코드) 시에만 자동으로 재시작합니다."
        case .always: return "종료 코드와 관계없이 항상 자동으로 재시작합니다."
        }
    }

    private var activeEnvCount: Int {
        envItems.filter {
            !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
    }

    private var advancedSummary: String {
        let restartPolicyLabel = JobDisplayFormatting.restartPolicyLabel(restartPolicy)
        let envCount = activeEnvCount
        if envCount > 0 {
            return "재시작: \(restartPolicyLabel) · 환경 변수 \(envCount)개"
        }
        return "재시작: \(restartPolicyLabel)"
    }

    private var duplicateEnvKeys: Set<String> {
        var seen = Set<String>()
        var duplicates = Set<String>()
        for item in envItems {
            let key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !seen.insert(key).inserted { duplicates.insert(key) }
        }
        return duplicates
    }

    private var canSubmit: Bool {
        !viewModel.isSubmittingForm && viewModel.isConnected
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && nameValidationError == nil
            && !commandLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && commandFeedback?.isError != true
            && (kind != .cron || cronAnalysis.error == nil)
            && duplicateEnvKeys.isEmpty
    }

    private var isDirty: Bool {
        let job = editingJob
        let environment = job?.environment ?? [:]
        return name != (job?.name ?? "")
            || kind != (job?.kind ?? .keepAlive)
            || cronExpression != (job?.cronExpression ?? "0 3 * * *")
            || missedPolicy != (job?.missedSchedulePolicy ?? .skip)
            || restartPolicy != (job?.restartPolicy ?? JobDefinition.defaultRestartPolicy(for: .keepAlive))
            || enabled != (job?.enabled ?? true)
            || commandLine != CommandTokenizer.format(job?.command ?? [])
            || workingDirectory != (job?.workingDirectory ?? "")
            || !envItems.elementsEqual(environment.keys.sorted()) { item, key in
                item.key == key && item.value == environment[key]
            }
    }

    private var editHint: String {
        if !enabled { return "비활성화하면 실행 중인 작업은 중지됩니다." }
        switch kind {
        case .cron: return "실행 중인 예약 작업은 중단하지 않고 다음 일정부터 새 설정을 적용합니다."
        case .keepAlive:
            if viewModel.jobs.first(where: { $0.job.name == name })?.isRunning == true {
                return "실행 중인 상시 작업은 저장 시 재시작됩니다."
            }
            return "중지된 상시 작업은 저장해도 자동 시작되지 않습니다."
        case .onLogin: return "현재 실행 중인 작업이면 새 설정으로 재시작됩니다."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerView

            Divider()

            ScrollView {
                VStack(spacing: 16) {
                    basicInfoCard

                    if kind == .cron {
                        scheduleCard
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    executionCard

                    advancedCard
                }
                .padding(20)
                .animation(.snappy(duration: 0.22), value: kind)
                .animation(.snappy(duration: 0.22), value: showAdvanced)
            }
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            footerView
        }
        .onAppear {
            focusedField = isEditing ? .command : .name
        }
        .onChange(of: kind) {
            if !hasCustomizedRestartPolicy {
                restartPolicy = JobDefinition.defaultRestartPolicy(for: kind)
            }
        }
        .alert("변경 사항을 버릴까요?", isPresented: $confirmDiscard) {
            Button("버리기", role: .destructive, action: closeEditor)
            Button("취소", role: .cancel) {}
        }
    }

    private var headerView: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: kindSymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(isEditing ? name : "새 작업 추가")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(kindSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isEditing {
                Toggle("활성화", isOn: $enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var basicInfoCard: some View {
        EditorCard(title: "기본 정보") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 12) {
                    Text("작업 이름")
                        .font(.callout)
                        .frame(width: 78, alignment: .leading)

                    if isEditing {
                        HStack(spacing: 6) {
                            Text(name)
                                .font(.system(.callout, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Label("변경 불가", systemImage: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    } else {
                        TextField("예: heartbeat, backup-daily", text: $name)
                            .textFieldStyle(.plain)
                            .font(.system(.body, design: .monospaced))
                            .focused($focusedField, equals: .name)
                            .subtleInputSurface(
                                isFocused: focusedField == .name,
                                isError: nameValidationError != nil
                            )
                    }
                }

                if !isEditing {
                    HStack(spacing: 4) {
                        if let error = nameValidationError {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.red)
                            Text(error)
                                .foregroundStyle(.red)
                        } else {
                            Text("영문·숫자·._- 사용 가능")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption2)
                    .padding(.leading, 90)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()
                .padding(.leading, 14)

            HStack(alignment: .center, spacing: 12) {
                Text("실행 유형")
                    .font(.callout)
                    .frame(width: 78, alignment: .leading)

                Picker("실행 유형", selection: $kind) {
                    Text(JobDisplayFormatting.kindLabel(.keepAlive)).tag(JobKind.keepAlive)
                    Text(JobDisplayFormatting.kindLabel(.cron)).tag(JobKind.cron)
                    Text(JobDisplayFormatting.kindLabel(.onLogin)).tag(JobKind.onLogin)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if !isEditing {
                HStack {
                    Toggle("등록 후 활성화", isOn: $enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    if kind == .keepAlive && enabled {
                        Text("활성화된 상시 작업은 저장 즉시 시작됩니다.")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
    }

    private var scheduleCard: some View {
        let analysis = cronAnalysis
        return EditorCard(title: "일정", accessory: "Cron") {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(CronPreset.defaults) { preset in
                            let isSelected = cronExpression.trimmingCharacters(in: .whitespacesAndNewlines) == preset.expression
                            Button {
                                cronExpression = preset.expression
                            } label: {
                                Text(preset.label)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.85))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                                    .overlay(
                                        Capsule()
                                            .stroke(isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.1), lineWidth: 1)
                                    )
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    TextField("예: 0 3 * * * 또는 @daily", text: $cronExpression)
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .monospaced))
                        .focused($focusedField, equals: .cron)
                        .subtleInputSurface(
                            isFocused: focusedField == .cron,
                            isError: analysis.error != nil
                        )

                    Text("분 · 시 · 일 · 월 · 요일  |  @hourly, @daily 지원")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)
                }

                if let error = analysis.error {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.top, 1)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.red.opacity(0.22), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.badge.checkmark")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                            Text(analysis.summary)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        if !analysis.nextRuns.isEmpty {
                            let formatted = analysis.nextRuns
                                .map { JobDisplayFormatting.formatNextRun($0) }
                                .joined(separator: "  ·  ")
                            Text("다음 실행: \(formatted)")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.2), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()
                .padding(.leading, 14)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 12) {
                    Text("놓친 예약")
                        .font(.callout)
                        .frame(width: 78, alignment: .leading)

                    Picker("놓친 예약", selection: $missedPolicy) {
                        Text("건너뛰기").tag(MissedSchedulePolicy.skip)
                        Text("1회 보정 실행").tag(MissedSchedulePolicy.runOnce)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Text("잠자기 또는 데몬 중단으로 놓친 일정을 복구 시 1회 실행합니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 90)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private var executionCard: some View {
        EditorCard(title: "실행 설정") {
            VStack(alignment: .leading, spacing: 6) {
                Text("실행 명령")
                    .font(.callout)

                TextField("예: /usr/bin/python3 -m http.server 8080", text: $commandLine)
                    .textFieldStyle(.plain)
                    .font(.system(.body, design: .monospaced))
                    .focused($focusedField, equals: .command)
                    .subtleInputSurface(
                        isFocused: focusedField == .command,
                        isError: commandFeedback?.isError == true
                    )

                if let feedback = commandFeedback {
                    HStack(spacing: 4) {
                        if feedback.isError {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.red)
                        }
                        Text(feedback.text)
                            .foregroundStyle(feedback.isError ? Color.red : Color.secondary)
                    }
                    .font(.caption2)
                    .padding(.horizontal, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()
                .padding(.leading, 14)

            HStack(alignment: .center, spacing: 10) {
                Text("작업 디렉터리")
                    .font(.callout)
                    .frame(width: 78, alignment: .leading)

                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("선택 사항 (기본: 홈 디렉터리)", text: $workingDirectory)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($focusedField, equals: .workingDirectory)
                    if !workingDirectory.isEmpty {
                        Button {
                            workingDirectory = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("디렉터리 지우기")
                    }
                }
                .subtleInputSurface(isFocused: focusedField == .workingDirectory)

                Button("선택…") {
                    pickWorkingDirectory()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showAdvanced.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                    Text("고급 설정")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if !showAdvanced {
                        Text(advancedSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showAdvanced {
                Divider()
                    .padding(.leading, 14)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 12) {
                        Text("재시작 정책")
                            .font(.callout)
                            .frame(width: 78, alignment: .leading)

                        Picker("재시작 정책", selection: Binding(
                            get: { restartPolicy },
                            set: {
                                hasCustomizedRestartPolicy = true
                                restartPolicy = $0
                            }
                        )) {
                            ForEach(RestartPolicy.allCases, id: \.self) { policy in
                                Text(JobDisplayFormatting.restartPolicyLabel(policy)).tag(policy)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Text(restartPolicyDescription)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 90)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider()
                    .padding(.leading, 14)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("환경 변수")
                            .font(.callout)
                        Spacer()
                        Button {
                            envItems.append(EnvVarItem(key: "", value: ""))
                        } label: {
                            Label("추가", systemImage: "plus")
                        }
                        .controlSize(.small)
                    }

                    if envItems.isEmpty {
                        Text("필요한 경우 KEY=VALUE 환경 변수를 추가하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        let duplicates = duplicateEnvKeys
                        VStack(spacing: 6) {
                            ForEach($envItems) { $item in
                                let duplicate = duplicates.contains(item.key.trimmingCharacters(in: .whitespacesAndNewlines))
                                HStack(spacing: 6) {
                                    TextField("KEY", text: $item.key)
                                        .textFieldStyle(.plain)
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(maxWidth: 150)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(Color(nsColor: .textBackgroundColor))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .stroke(duplicate ? Color.red : Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .onChange(of: item.key) { _, newValue in
                                            guard let eqIndex = newValue.firstIndex(of: "=") else { return }
                                            let parsedKey = String(newValue[..<eqIndex])
                                            let parsedValue = String(newValue[newValue.index(after: eqIndex)...])
                                            item.key = parsedKey
                                            item.value = parsedValue
                                        }

                                    Text("=")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)

                                    TextField("VALUE", text: $item.value)
                                        .textFieldStyle(.plain)
                                        .font(.system(.caption, design: .monospaced))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(Color(nsColor: .textBackgroundColor))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .stroke(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                                    Button {
                                        envItems.removeAll { $0.id == item.id }
                                    } label: {
                                        Image(systemName: "minus.circle")
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("환경 변수 제거")
                                }
                            }
                        }
                        if !duplicates.isEmpty {
                            Text("중복된 환경 변수 키: \(duplicates.sorted().joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var footerView: some View {
        HStack(spacing: 10) {
            if let formError {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                    Text(formError)
                        .font(.caption)
                        .lineLimit(2)
                }
                .foregroundStyle(.red)
            } else if isEditing {
                Text(editHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if viewModel.isSubmittingForm {
                ProgressView()
                    .controlSize(.small)
            }

            Button("취소") {
                if isDirty { confirmDiscard = true } else { closeEditor() }
            }
            .disabled(viewModel.isSubmittingForm)
            .keyboardShortcut(.cancelAction)

            Button(isEditing ? "저장" : "작업 추가") {
                Task { await submit() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmit)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func pickWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        let directory = (workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue {
            panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        panel.begin { response in
            if response == .OK, let url = panel.url {
                workingDirectory = url.path
            }
        }
    }

    private func closeEditor() {
        if !isEditing { resetForm() }
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func resetForm() {
        name = ""
        kind = .keepAlive
        cronExpression = "0 3 * * *"
        missedPolicy = .skip
        hasCustomizedRestartPolicy = false
        restartPolicy = JobDefinition.defaultRestartPolicy(for: .keepAlive)
        commandLine = ""
        workingDirectory = ""
        envItems = []
        enabled = true
        showAdvanced = false
        formError = nil
    }

    private func submit() async {
        guard canSubmit else { return }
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
            for item in envItems {
                let k = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let v = item.value
                if k.isEmpty && v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                envDict[k] = v
            }
            try JobDefinition.validateEnvironment(envDict)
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
                closeEditor()
            } else {
                formError = viewModel.actionError ?? (isEditing ? "저장에 실패했습니다." : "등록에 실패했습니다.")
            }
        } catch {
            formError = error.localizedDescription
        }
    }
}
