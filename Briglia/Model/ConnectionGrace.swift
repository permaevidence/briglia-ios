import Foundation

/// (Media slice, owner request of 2026-11-29 23:06) a quiet "Connecting…"
/// instead of "Computer offline" while the phone is simply reconnecting.
///
/// What drives the offline state on the real link layer is the phone's own
/// connections: `LiveLink.isOnline` is "the link reconciled its file and at
/// least one relay is up" (`PhoneHost.Snapshot.relaysUp > 0`). It is not the
/// computer's presence: the phone has no reading of that. When the app comes
/// to the front, the system has usually closed its sockets, so for a moment
/// no relay is up and the banner appeared, every time.
///
/// The rule (the owner's):
/// - a grace period of `seconds` (10 s) begins at launch, when the app comes
///   back to the front, and when the link drops (it was online, it is not:
///   it is reconnecting);
/// - during it the state is `connecting` (the header's "Connecting…"), never
///   `offline`, and the banner is not shown;
/// - online ends it at once; when it ends and the link is still not online,
///   the state is `offline` (the banner and "Computer offline", as before);
/// - behind (the app in the background) no grace begins and none runs; the
///   state keeps what was on the screen when the app left (only the system's
///   picture of the app shows it), and the return decides again at once.
///
/// **Not a new way to hide an outage:** when the app went behind while
/// "Computer offline" was already shown (the grace had run out: the user had
/// seen the outage), coming back to the front begins no grace: the banner is
/// shown at once and goes as soon as a relay is up. A grace only ever delays
/// the banner by `seconds`, once per launch, return or drop; a drop needs the
/// link to have been online first, so a link that never comes up shows the
/// banner `seconds` after launch.
///
/// (Build 5, owner request of 2026-12-06) **the quiet return.** "Connecting…"
/// appeared at every return to the front, for as long as the reconnection
/// took. Now, when the app comes back to the front from behind and was not
/// showing an outage when it left, for `quietSeconds` (2.5 s) the screens keep
/// what they showed when the app left (`holding`; `LiveLink` keeps that
/// state), and only then "Connecting…" (until the 10 s grace ends, then the
/// banner, as before). The same holds while the app is behind, so the first
/// frame of the return is not "Connecting…" either. The link's own state is
/// not touched: a text sent meanwhile is marked as waiting or sending, as the
/// connections are, and is queued durably as always. A drop in front and a
/// launch are as before (no hold).
struct ConnectionGrace: Equatable {
    /// The grace period, in seconds (owner: "about 10 s").
    static let seconds: TimeInterval = 10
    /// (Build 5) the quiet return, in seconds (owner: "about 2 to 3 s").
    static let quietSeconds: TimeInterval = 2.5

    /// (Build 5) when the quiet return ends (nil: none runs).
    private(set) var quietUntil: Date?
    /// When the running grace ends (nil: none runs).
    private(set) var until: Date?
    /// The link's online state at the last observation.
    private var wasOnline = false
    /// The app is behind (between `background` and `foreground`).
    private var behind = false
    /// "Computer offline" was being shown when the app went behind.
    private var outageShownWhenLeft = false

    init() {}

    /// The app started: the link is connecting.
    mutating func launched(now: Date) {
        until = now.addingTimeInterval(Self.seconds)
        quietUntil = nil
        behind = false
    }

    /// The app came back to the front. Only a return from behind (after
    /// `background`) begins a grace: the app made active again without having
    /// been behind (Control Center, a system alert, the app switcher left
    /// at once) keeps what is shown, so an outage already shown stays shown
    /// (Codex round 1, R7: every activation began a new grace).
    mutating func foreground(now: Date) {
        guard behind else { return }
        until = outageShownWhenLeft ? nil : now.addingTimeInterval(Self.seconds)
        quietUntil = outageShownWhenLeft ? nil : now.addingTimeInterval(Self.quietSeconds)
        outageShownWhenLeft = false
        behind = false
    }

    /// The app went behind: what was shown is remembered, and the grace ends
    /// (nothing is shown behind; the return begins its own).
    mutating func background(online: Bool, now: Date) {
        outageShownWhenLeft = !online && !connecting(online: online, now: now)
        until = nil
        quietUntil = nil
        behind = true
    }

    /// The link's state, every time it changes. Online ends the grace; a
    /// drop (online before, not now) in front begins one.
    mutating func observe(online: Bool, now: Date) {
        if online {
            until = nil
            // (Codex round 2) not the hold: a report of the connection from
            // before the return (still up) may come before the return's own
            // reconciliation drops it; the hold ends by its own time.
        } else if wasOnline, !behind {
            until = now.addingTimeInterval(Self.seconds)
            // (Codex round 1, finding 5) the return's own reconnection (a new
            // session with the computer, the connection still up) drops the
            // link for a moment: a hold that runs goes on. A drop with no hold
            // running is shown as before.
        }
        wasOnline = online
    }

    /// Whether the not-online link is shown as connecting at `now`.
    func connecting(online: Bool, now: Date) -> Bool {
        guard !online else { return false }
        // Behind, nothing is on the screen but the system's picture of it:
        // it keeps what was shown when the app left (the return decides
        // again, at once).
        if behind { return !outageShownWhenLeft }
        guard let until else { return false }
        return now < until
    }

    /// (Build 5) whether the not-online link is shown as it was when the app
    /// left: behind (unless an outage was shown then), and during the quiet
    /// return. Checked before `connecting`.
    func holding(online: Bool, now: Date) -> Bool {
        guard !online else { return false }
        if behind { return !outageShownWhenLeft }
        guard let quietUntil else { return false }
        return now < quietUntil
    }

    /// When the view must be asked again (the hold's or the grace's end), if
    /// one runs.
    func refreshAt(online: Bool, now: Date) -> Date? {
        guard !behind else { return nil }
        if holding(online: online, now: now) { return quietUntil }
        guard connecting(online: online, now: now) else { return nil }
        return until
    }
}

/// (Media slice) The one look at the running grace's end: the screens are
/// asked to read the state again then (nothing else changes at that moment).
/// Every `schedule` replaces the look standing, so none of an earlier grace
/// can fire; `nil` (no grace runs) leaves none.
final class GraceLook {
    private var item: DispatchWorkItem?

    /// Whether a look is waiting (for the tests).
    var waiting: Bool { item != nil }

    func schedule(at end: Date?, look: @escaping () -> Void) {
        item?.cancel()
        item = nil
        guard let end else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.item = nil
            look()
        }
        item = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end.timeIntervalSinceNow) + 0.05, execute: work)
    }
}
