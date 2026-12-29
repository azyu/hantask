import Foundation

public struct CronExpression: Sendable, Equatable {
    public let rawValue: String
    public let minutes: Set<Int>
    public let hours: Set<Int>
    public let daysOfMonth: Set<Int>
    public let months: Set<Int>
    public let daysOfWeek: Set<Int>
    public let isDayOfMonthWildcard: Bool
    public let isDayOfWeekWildcard: Bool

    public init(_ expression: String) throws {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw HanTaskError.invalidCronExpression(expression)
        }

        let normalized: String
        switch trimmed.lowercased() {
        case "@hourly":
            normalized = "0 * * * *"
        case "@daily", "@midnight":
            normalized = "0 0 * * *"
        case "@weekly":
            normalized = "0 0 * * 0"
        case "@monthly":
            normalized = "0 0 1 * *"
        case "@yearly", "@annually":
            normalized = "0 0 1 1 *"
        default:
            normalized = trimmed
        }

        let fields = normalized.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard fields.count == 5 else {
            throw HanTaskError.invalidCronExpression(expression)
        }

        let parsedMinutes = try Self.parseField(fields[0], bounds: 0...59, normalize: nil, raw: expression)
        let parsedHours = try Self.parseField(fields[1], bounds: 0...23, normalize: nil, raw: expression)
        let parsedDOM = try Self.parseField(fields[2], bounds: 1...31, normalize: nil, raw: expression)
        let parsedMonths = try Self.parseField(fields[3], bounds: 1...12, normalize: nil, raw: expression)
        let parsedDOW = try Self.parseField(fields[4], bounds: 0...7, normalize: { $0 == 7 ? 0 : $0 }, raw: expression)

        self.rawValue = trimmed
        self.minutes = parsedMinutes.values
        self.hours = parsedHours.values
        self.daysOfMonth = parsedDOM.values
        self.months = parsedMonths.values
        self.daysOfWeek = parsedDOW.values
        self.isDayOfMonthWildcard = parsedDOM.isWildcard
        self.isDayOfWeekWildcard = parsedDOW.isWildcard
    }

    private struct ParsedField {
        let values: Set<Int>
        let isWildcard: Bool
    }

    private static func parseField(
        _ field: String,
        bounds: ClosedRange<Int>,
        normalize: ((Int) -> Int)?,
        raw: String
    ) throws -> ParsedField {
        guard !field.isEmpty else {
            throw HanTaskError.invalidCronExpression(raw)
        }

        let isWildcard = field == "*"
        var values = Set<Int>()

        for part in field.split(separator: ",", omittingEmptySubsequences: false) {
            guard !part.isEmpty else {
                throw HanTaskError.invalidCronExpression(raw)
            }
            let stepParts = part.split(separator: "/", omittingEmptySubsequences: false)
            guard stepParts.count == 1 || stepParts.count == 2 else {
                throw HanTaskError.invalidCronExpression(raw)
            }

            let rangeToken = String(stepParts[0])
            let step: Int
            if stepParts.count == 2 {
                guard let parsedStep = Int(stepParts[1]), parsedStep > 0 else {
                    throw HanTaskError.invalidCronExpression(raw)
                }
                step = parsedStep
            } else {
                step = 1
            }

            let start: Int
            let end: Int
            if rangeToken == "*" {
                start = bounds.lowerBound
                end = bounds.upperBound
            } else if rangeToken.contains("-") {
                let rangeParts = rangeToken.split(separator: "-", omittingEmptySubsequences: false)
                guard rangeParts.count == 2,
                      let s = Int(rangeParts[0]),
                      let e = Int(rangeParts[1]),
                      bounds.contains(s),
                      bounds.contains(e),
                      s <= e
                else {
                    throw HanTaskError.invalidCronExpression(raw)
                }
                start = s
                end = e
            } else {
                guard let single = Int(rangeToken), bounds.contains(single) else {
                    throw HanTaskError.invalidCronExpression(raw)
                }
                start = single
                end = (stepParts.count == 2) ? bounds.upperBound : single
            }

            var v = start
            while v <= end {
                values.insert(normalize?(v) ?? v)
                v += step
            }
        }

        guard !values.isEmpty else {
            throw HanTaskError.invalidCronExpression(raw)
        }

        return ParsedField(values: values, isWildcard: isWildcard)
    }

    public func matches(_ date: Date, calendar: Calendar = .current) -> Bool {
        let comps = calendar.dateComponents([.month, .day, .weekday, .hour, .minute], from: date)
        guard let month = comps.month,
              let day = comps.day,
              let weekday = comps.weekday,
              let hour = comps.hour,
              let minute = comps.minute
        else {
            return false
        }

        guard months.contains(month), hours.contains(hour), minutes.contains(minute) else {
            return false
        }

        let cronWeekday = weekday - 1 // Calendar: 1=Sun..7=Sat -> Cron: 0=Sun..6=Sat
        return matchesDay(dayOfMonth: day, dayOfWeek: cronWeekday)
    }

    private func matchesDay(dayOfMonth: Int, dayOfWeek: Int) -> Bool {
        let domMatch = daysOfMonth.contains(dayOfMonth)
        let dowMatch = daysOfWeek.contains(dayOfWeek)
        if isDayOfMonthWildcard && isDayOfWeekWildcard {
            return true
        } else if isDayOfMonthWildcard {
            return dowMatch
        } else if isDayOfWeekWildcard {
            return domMatch
        } else {
            // Standard cron semantics: union when both DOM and DOW are restricted.
            return domMatch || dowMatch
        }
    }

    public func nextDate(after date: Date, calendar: Calendar = .current) -> Date? {
        var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        comps.second = 0
        comps.nanosecond = 0
        guard let base = calendar.date(from: comps),
              var candidate = calendar.date(byAdding: .minute, value: 1, to: base),
              let limit = calendar.date(byAdding: .year, value: 4, to: base)
        else {
            return nil
        }

        let sortedMinutes = minutes.sorted()
        let sortedHours = hours.sorted()

        while candidate <= limit {
            let c = calendar.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: candidate)
            guard let year = c.year,
                  let month = c.month,
                  let day = c.day,
                  let weekday = c.weekday,
                  let hour = c.hour,
                  let minute = c.minute
            else {
                return nil
            }

            if !months.contains(month) {
                var nextComps = DateComponents(year: year, month: month + 1, day: 1, hour: 0, minute: 0, second: 0)
                if month == 12 {
                    nextComps.year = year + 1
                    nextComps.month = 1
                }
                guard let next = calendar.date(from: nextComps) else { return nil }
                candidate = next
                continue
            }

            let cronWeekday = weekday - 1
            if !matchesDay(dayOfMonth: day, dayOfWeek: cronWeekday) {
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: candidate)) else {
                    return nil
                }
                candidate = nextDay
                continue
            }

            if !hours.contains(hour) {
                if let nextHour = sortedHours.first(where: { $0 > hour }) {
                    guard let next = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: nextHour, minute: sortedMinutes[0], second: 0)) else {
                        return nil
                    }
                    candidate = next
                } else {
                    guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: candidate)) else {
                        return nil
                    }
                    candidate = nextDay
                }
                continue
            }

            if !minutes.contains(minute) {
                if let nextMinute = sortedMinutes.first(where: { $0 > minute }) {
                    guard let next = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: nextMinute, second: 0)) else {
                        return nil
                    }
                    candidate = next
                } else if let nextHour = sortedHours.first(where: { $0 > hour }) {
                    guard let next = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: nextHour, minute: sortedMinutes[0], second: 0)) else {
                        return nil
                    }
                    candidate = next
                } else {
                    guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: candidate)) else {
                        return nil
                    }
                    candidate = nextDay
                }
                continue
            }

            return candidate
        }

        return nil
    }
}
