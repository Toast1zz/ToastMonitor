import XCTest
@testable import ToastMonitor

final class DashDayAxisTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.firstWeekday = 2 // Monday
        return c
    }

    private func window(from start: DateComponents, days: Int) -> ClosedRange<Date> {
        let first = calendar.date(from: start)!
        return first...calendar.date(byAdding: .day, value: days, to: first)!
    }

    func testUnitFollowsWindowLength() {
        XCTAssertEqual(DashDayAxis.unit(days: 7), .day)
        XCTAssertEqual(DashDayAxis.unit(days: 30), .week)
        XCTAssertEqual(DashDayAxis.unit(days: 90), .month)
        XCTAssertEqual(DashDayAxis.unit(days: 500), .quarter)
    }

    func testThirtyDaysLabelsMondaysAtMidday() {
        let ticks = DashDayAxis.ticks(in: window(from: DateComponents(year: 2026, month: 11, day: 12), days: 30),
                                      calendar: calendar)
        XCTAssertFalse(ticks.isEmpty)
        for tick in ticks {
            XCTAssertEqual(calendar.component(.weekday, from: tick), 2)
            XCTAssertEqual(calendar.component(.hour, from: tick), 12)
        }
    }

    func testNinetyDaysLabelsFirstOfEachMonth() {
        let ticks = DashDayAxis.ticks(in: window(from: DateComponents(year: 2026, month: 9, day: 13), days: 90),
                                      calendar: calendar)
        XCTAssertEqual(ticks.map { calendar.component(.month, from: $0) }, [10, 11, 12])
        XCTAssertTrue(ticks.allSatisfy { calendar.component(.day, from: $0) == 1 })
    }

    func testLongHistoryLabelsQuarters() {
        let ticks = DashDayAxis.ticks(in: window(from: DateComponents(year: 2025, month: 2, day: 1), days: 500),
                                      calendar: calendar)
        XCTAssertTrue(ticks.allSatisfy { [1, 4, 7, 10].contains(calendar.component(.month, from: $0)) })
    }
}
