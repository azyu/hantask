import Foundation
import HanTaskCore
import XCTest

final class CronExpressionTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0))!
    }

    func testStandardDailyExpression() throws {
        let cron = try CronExpression("0 3 * * *")
        XCTAssertTrue(cron.matches(date(year: 2026, month: 12, day: 29, hour: 3, minute: 0), calendar: utcCalendar))
        XCTAssertFalse(cron.matches(date(year: 2026, month: 12, day: 29, hour: 3, minute: 1), calendar: utcCalendar))

        let next = cron.nextDate(after: date(year: 2026, month: 12, day: 29, hour: 3, minute: 0), calendar: utcCalendar)
        XCTAssertEqual(next, date(year: 2026, month: 12, day: 30, hour: 3, minute: 0))
    }

    func testStepRangeAndList() throws {
        let cron = try CronExpression("*/15 9-11 1,15 * *")
        XCTAssertEqual(cron.minutes, [0, 15, 30, 45])
        XCTAssertEqual(cron.hours, [9, 10, 11])
        XCTAssertEqual(cron.daysOfMonth, [1, 15])

        let next = cron.nextDate(after: date(year: 2026, month: 1, day: 1, hour: 11, minute: 45), calendar: utcCalendar)
        XCTAssertEqual(next, date(year: 2026, month: 1, day: 15, hour: 9, minute: 0))
    }

    func testMacrosAndSundaySeven() throws {
        let weekly = try CronExpression("@weekly")
        XCTAssertEqual(weekly.daysOfWeek, [0])

        let sunSeven = try CronExpression("30 8 * * 7")
        XCTAssertEqual(sunSeven.daysOfWeek, [0])
        // 2026-12-27 is Sunday
        XCTAssertTrue(sunSeven.matches(date(year: 2026, month: 12, day: 27, hour: 8, minute: 30), calendar: utcCalendar))
    }

    func testDOMAndDOWUnionSemantics() throws {
        // 15th of month OR Monday (1)
        let cron = try CronExpression("0 12 15 * 1")
        // 2026-12-28 is Monday (not 15th)
        XCTAssertTrue(cron.matches(date(year: 2026, month: 12, day: 28, hour: 12, minute: 0), calendar: utcCalendar))
        // 2026-12-15 is Tuesday (15th, not Monday)
        XCTAssertTrue(cron.matches(date(year: 2026, month: 12, day: 15, hour: 12, minute: 0), calendar: utcCalendar))
        // 2026-12-16 is Wednesday (neither)
        XCTAssertFalse(cron.matches(date(year: 2026, month: 12, day: 16, hour: 12, minute: 0), calendar: utcCalendar))
    }

    func testYearBoundaryRollover() throws {
        let cron = try CronExpression("0 0 1 1 *")
        let next = cron.nextDate(after: date(year: 2026, month: 12, day: 31, hour: 23, minute: 59), calendar: utcCalendar)
        XCTAssertEqual(next, date(year: 2027, month: 1, day: 1, hour: 0, minute: 0))
    }

    func testInvalidExpressionsThrow() {
        XCTAssertThrowsError(try CronExpression(""))
        XCTAssertThrowsError(try CronExpression("0 3 * *"))
        XCTAssertThrowsError(try CronExpression("60 3 * * *"))
        XCTAssertThrowsError(try CronExpression("0 24 * * *"))
        XCTAssertThrowsError(try CronExpression("*/0 * * * *"))
    }

    func testLargeStepDoesNotOverflow() throws {
        XCTAssertEqual(try CronExpression("1/9223372036854775807 * * * *").minutes, [1])
        XCTAssertEqual(try CronExpression("0/9223372036854775807 * * * *").minutes, [0])
    }

    func testDSTFallBackNextDateStrictlyAdvances() throws {
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = TimeZone(identifier: "America/New_York")!
        let cron = try CronExpression("30 1 * * *")
        let second = date(year: 2026, month: 11, day: 1, hour: 6, minute: 30)
        let next = try XCTUnwrap(cron.nextDate(after: second, calendar: ny))
        XCTAssertGreaterThan(next, second)
        XCTAssertEqual(next, date(year: 2026, month: 11, day: 2, hour: 6, minute: 30))
        XCTAssertEqual(cron.nextDate(after: second.addingTimeInterval(-3600), calendar: ny), second)
        XCTAssertEqual(cron.nextDate(after: second.addingTimeInterval(-600), calendar: ny), second)
    }

    func testDSTSpringForwardNextDateAdvances() throws {
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = TimeZone(identifier: "America/New_York")!
        let beforeGap = date(year: 2026, month: 3, day: 8, hour: 6, minute: 59)
        let cron = try CronExpression("30 2 * * *")
        let next = try XCTUnwrap(cron.nextDate(after: beforeGap, calendar: ny))
        XCTAssertGreaterThan(next, beforeGap)
        XCTAssertEqual(next, date(year: 2026, month: 3, day: 9, hour: 6, minute: 30))
    }
}
