import Foundation

/// The days of a chat: where one begins, and what it is called.
enum ChatDays {
    /// A message with the day's label above it.
    struct Start: Equatable {
        let id: UUID
        let date: Date
    }

    /// The first message shown, then each one of another day than the
    /// message before it. The calendar is asked once a day, not once a
    /// message: this runs while the chat is scrolled.
    static func starts(in rows: ArraySlice<ChatMessage>, calendar: Calendar = .current) -> [Start] {
        var result: [Start] = []
        var day: DateInterval?
        for message in rows {
            if let day, message.date >= day.start, message.date < day.end { continue }
            day = calendar.dateInterval(of: .day, for: message.date)
            result.append(Start(id: message.id, date: message.date))
        }
        return result
    }

    /// "Today", "Yesterday", then "Monday, December 21" as the phone's
    /// region writes it, with the year when it is not this one.
    static func title(of date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return L("Today") }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: before) {
            return L("Yesterday")
        }
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.wide).day().month(.wide)
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        let text = date.formatted(style)
        return text.prefix(1).uppercased(with: locale) + text.dropFirst()
    }
}
