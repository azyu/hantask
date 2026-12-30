import Foundation
import HanTaskCore

enum JobDisplayFormatting {
    static func kindLabel(_ kind: JobKind) -> String {
        switch kind {
        case .keepAlive: "상시 실행"
        case .cron: "예약 실행"
        case .onLogin: "데몬 시작 시"
        }
    }

    static func kindShortLabel(_ kind: JobKind) -> String {
        switch kind {
        case .keepAlive: "상시"
        case .cron: "예약"
        case .onLogin: "시작 시"
        }
    }

    static func restartPolicyLabel(_ policy: RestartPolicy) -> String {
        switch policy {
        case .never: "안 함"
        case .onFailure: "실패 시"
        case .always: "항상"
        }
    }

    static func runStatusLabel(_ status: RunStatus) -> String {
        switch status {
        case .running: "실행 중"
        case .succeeded: "성공"
        case .failed: "실패"
        case .stopped: "중지됨"
        }
    }

    static func triggerLabel(_ trigger: String) -> String {
        switch trigger {
        case "keep-alive": "상시 시작"
        case "cron": "예약"
        case "missed-cron": "놓친 예약 보정"
        case "on-login": "데몬 시작"
        case "manual": "수동"
        case "restart": "자동 재시작"
        case "config-update": "설정 변경"
        default: trigger
        }
    }

    static func formatNextRun(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
        if calendar.isDate(date, inSameDayAs: now) { return "오늘 \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return "내일 \(time)"
        }
        let year = calendar.component(.year, from: date)
        let prefix = year == calendar.component(.year, from: now) ? "" : "\(year)년 "
        return "\(prefix)\(calendar.component(.month, from: date))월 \(calendar.component(.day, from: date))일 \(time)"
    }

    static func formatDuration(from start: Date, to end: Date) -> String {
        let seconds = max(0, end.timeIntervalSince(start))
        if seconds < 1 { return String(format: "%.1f초", seconds) }
        let whole = Int(seconds)
        if whole < 60 { return "\(whole)초" }
        if whole < 3600 { return "\(whole / 60)분 \(whole % 60)초" }
        return "\(whole / 3600)시간 \(whole % 3600 / 60)분"
    }

    static func formatRestartCountdown(until date: Date, now: Date = Date()) -> String {
        let secs = max(1, Int(ceil(date.timeIntervalSince(now))))
        return "\(secs)초 후 재시작"
    }
}
