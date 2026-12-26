import XCTest

/// (Build 8) where the day changes in a chat and what each day is called.
final class ChatDaysTests: XCTestCase {
    private func calendar(_ zone: String = "Europe/Rome") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }
    private func at(_ text: String, _ zone: String = "Europe/Rome") -> Date {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: zone)
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format.date(from: text)!
    }
    private func starts(_ dates: [Date], from first: Int = 0, _ calendar: Calendar) -> [Int] {
        let rows = dates.map { ChatMessage(.assistant, at: $0, "") }
        return ChatDays.starts(in: rows[first...], calendar: calendar).map { start in rows.firstIndex { $0.id == start.id }! }
    }

    func testALabelForTheFirstMessageShownAndForEachNewDay() {
        let dates = ["2026-12-20 09:00:00", "2026-12-20 23:59:59", "2026-12-21 00:00:00", "2026-12-21 18:00:00", "2026-12-23 08:00:00"].map { at($0) }
        XCTAssertEqual(starts(dates, calendar()), [0, 2, 4])
        XCTAssertEqual(starts(dates, from: 3, calendar()), [3, 4], "the first one shown has its day even in the middle of it")
        XCTAssertEqual(starts([], calendar()), [])
    }

    func testAMessageOutOfOrderIsUnderItsOwnDay() {
        let dates = ["2026-12-21 10:00:00", "2026-12-20 23:00:00", "2026-12-21 10:05:00"].map { at($0) }
        XCTAssertEqual(starts(dates, calendar()), [0, 1, 2])
    }

    func testTheLongAndTheShortDayOfTheYear() {
        let long = ["2026-10-25 00:10:00", "2026-10-25 23:50:00", "2026-10-26 00:10:00"].map { at($0) }
        XCTAssertEqual(starts(long, calendar()), [0, 2])
        let short = ["2026-03-29 00:10:00", "2026-03-29 23:50:00", "2026-03-30 00:10:00"].map { at($0) }
        XCTAssertEqual(starts(short, calendar()), [0, 2])
    }

    func testTheDayIsThatOfThePhonesTimeZone() {
        let dates = [at("2026-12-21 23:30:00"), at("2026-12-22 00:30:00")]
        XCTAssertEqual(starts(dates, calendar()), [0, 1])
        XCTAssertEqual(starts(dates, calendar("America/New_York")), [0])
    }

    func testTheNames() {
        let now = at("2027-01-01 00:30:00"), rome = calendar()
        func title(_ date: String, _ locale: String) -> String {
            ChatDays.title(of: at(date), now: now, calendar: rome, locale: Locale(identifier: locale))
        }
        XCTAssertEqual(title("2027-01-01 00:00:00", "en_US"), L("Today"))
        XCTAssertEqual(title("2026-12-31 08:00:00", "en_US"), L("Yesterday"), "also across the new year")
        XCTAssertEqual(title("2026-12-21 08:00:00", "en_US"), "Monday, December 21, 2026")
        XCTAssertEqual(title("2026-12-21 08:00:00", "it_IT"), "Lunedì 21 dicembre 2026")
        let later = at("2026-12-23 11:00:00")
        XCTAssertEqual(ChatDays.title(of: at("2026-12-21 08:00:00"), now: later, calendar: rome, locale: Locale(identifier: "it_IT")), "Lunedì 21 dicembre")
        XCTAssertEqual(ChatDays.title(of: at("2026-12-21 08:00:00"), now: later, calendar: rome, locale: Locale(identifier: "en_US")), "Monday, December 21")
    }
}
