import SwiftUI

/// The day, between two messages where it changes; and over the chat, near
/// its top, while the chat is scrolled.
struct DayLabel: View {
    let date: Date
    let now: Date
    var floats = false

    var body: some View {
        Text(verbatim: ChatDays.title(of: date, now: now))
            .font(.caption.weight(.medium))
            .foregroundStyle(Palette.inkSoft)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Palette.sunken, in: Capsule())
            .overlay { if floats { Capsule().strokeBorder(Palette.line, lineWidth: 0.5) } }
            .shadow(color: .black.opacity(floats ? 0.08 : 0), radius: 5, y: 2)
            .frame(maxWidth: .infinity)
            .accessibilityAddTraits(.isHeader)
    }
}

/// What the floating day needs from one update to the next without drawing
/// the chat again: when the chat last moved, and the day last shown.
@MainActor
final class DayFloat {
    struct Shown {
        let start: ChatDays.Start
        /// How far the next day's label pushes this one up.
        let push: CGFloat
    }

    /// From the top of the chat.
    static let inset: CGFloat = 8
    static let gap: CGFloat = 6
    var movedAt = ContinuousClock.now
    var last: Shown?

    /// How long the day stays after the chat stops.
    static var rest: Duration {
        #if DEBUG
        let longer = UserDefaults.standard.double(forKey: "demoDayRest")
        if longer > 0 { return .seconds(longer) }
        #endif
        return .seconds(1.2)
    }

    /// The day at `top`, a distance from the start of the messages. Nil above
    /// the first label, which is on the screen itself.
    static func shown(at top: CGFloat, labels: [UUID: DayFrame]) -> Shown? {
        let ordered = labels.sorted { $0.value.y < $1.value.y }
        guard let index = ordered.lastIndex(where: { $0.value.y <= top + inset }) else { return nil }
        let (id, label) = ordered[index]
        var push: CGFloat = 0
        if index + 1 < ordered.count {
            push = min(0, ordered[index + 1].value.y - (top + inset) - label.height - gap)
        }
        return Shown(start: ChatDays.Start(id: id, date: label.date), push: push)
    }
}

/// Where a day's label is in the messages' stack.
struct DayFrame: Equatable {
    let date: Date
    let y: CGFloat
    let height: CGFloat
}
