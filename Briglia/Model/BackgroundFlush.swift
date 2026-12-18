import Foundation

/// (Build 5, owner request of 2026-12-06) the app's extra time behind.
///
/// When the app goes behind, iOS suspends it within seconds unless it asks
/// for time (`UIApplication.beginBackgroundTask`): what was waiting to be sent
/// then waited for the return, and the connections were cut by the system
/// while the app slept (the return found them dead: "Connecting…" at every
/// return, owner's report).
///
/// The rule:
/// - going behind asks for the system's extra time, once (a second `entered`
///   while one runs keeps the one that runs);
/// - during it the connections stay up and what waits is sent (the link's own
///   resends, uploads under way);
/// - (Codex round 1, the coordinator's decision) it ends as soon as nothing is
///   waiting to be sent (`pending`, read without waiting for the link), after
///   at least `minimumHold` (2 s: a text sent as the app leaves is counted);
///   the close begins at the latest after `keepFor - closeWait` (so the whole
///   time is at most `keepFor`, 25 s; Codex round 2), or when the system says
///   less than `margin` (5 s) remains;
/// - at its end the connections are closed cleanly (`close`) **before** the time
///   is given back (`end`): `close` begins the close at once, off the main
///   actor, and says whether it was done; it is waited for at most `closeWait`
///   (3 s, within the margin) (finding 6); the host ignores a close for an
///   earlier departure or after the app came back;
/// - the system's expiry handler (the deadline itself): the close is begun (it
///   runs off the main actor at once: Codex round 2) and the time given back;
/// - a return to the front before then gives the time back at once, without
///   closing anything (`returned`).
///
/// No background mode is used: this is the ordinary finite-length task every
/// app may ask for, given back as soon as it is not needed.
@MainActor
final class BackgroundFlush {
    /// What the system offers (`UIApplication` in the app; a fake in tests).
    struct System {
        /// Begins a task; the closure is the system's expiry handler. Nil:
        /// the system gave no time.
        var begin: @MainActor (@escaping @MainActor () -> Void) -> Int?
        var end: @MainActor (Int) -> Void
        /// Seconds the system still grants (`backgroundTimeRemaining`).
        var remaining: @MainActor () -> TimeInterval
        /// Waits about one second (tests: returns at once).
        var pause: @MainActor () async -> Void = { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        /// Waits about a tenth of a second, while the close is waited for.
        var shortPause: @MainActor () async -> Void = { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    static let keepFor: TimeInterval = 25
    static let margin: TimeInterval = 5
    static let minimumHold: TimeInterval = 2
    static let closeWait: TimeInterval = 3

    private let system: System
    private let now: () -> Date
    /// The running task: the system's identifier and this run's number.
    private var task: (id: Int, run: Int)?
    private var runs = 0
    /// How the last run ended (for tests).
    enum Ending: Equatable { case returned, idle, timeUp, expired }
    private(set) var lastEnding: Ending?
    /// Whether the last close was seen done before the time was given back.
    private(set) var lastClosedInTime: Bool?

    init(system: System, now: @escaping () -> Date = Date.init) {
        self.system = system
        self.now = now
    }

    var running: Bool { task != nil }

    /// The app went behind. `pending`: whether anything is waiting to be sent,
    /// as the screens know it (never waits). `close`: begins closing the
    /// connections at once (not on the main actor) and returns the work, whose
    /// value says whether they were closed.
    func entered(pending: @escaping @MainActor () -> Bool, close: @escaping @MainActor () -> Task<Bool, Never>) {
        guard task == nil else { return }
        runs += 1
        let run = runs
        guard let id = system.begin({ [weak self] in self?.expired(run, close: close) }) else {
            // No time: the close is begun now, as at the time's end.
            _ = close()
            return
        }
        task = (id, run)
        let started = now()
        Task { @MainActor [weak self] in
            while let me = self, me.task?.run == run {
                let elapsed = me.now().timeIntervalSince(started)
                if elapsed >= Self.keepFor - Self.closeWait || me.system.remaining() < Self.margin {
                    await me.finish(run, .timeUp, close: close)
                    return
                }
                if elapsed >= Self.minimumHold, !pending() {
                    await me.finish(run, .idle, close: close)
                    return
                }
                let pause = me.system.pause
                await pause()
            }
        }
    }

    /// The app came back to the front: the time is given back, nothing closed.
    func returned() {
        guard let task else { return }
        self.task = nil
        lastEnding = .returned
        system.end(task.id)
    }

    /// The close, waited for at most `closeWait`, then the time given back
    /// (unless the app came back meanwhile: `returned` gave it back).
    private func finish(_ run: Int, _ ending: Ending, close: @escaping @MainActor () -> Task<Bool, Never>) async {
        guard let current = task, current.run == run else { return }
        lastEnding = ending
        let closed = Flag()
        let work = close()
        Task { @MainActor in
            closed.set = await work.value
        }
        let deadline = now().addingTimeInterval(Self.closeWait)
        while !closed.set, now() < deadline, task?.run == run {
            await system.shortPause()
        }
        guard let still = task, still.run == run else { return }
        lastClosedInTime = closed.set
        task = nil
        system.end(still.id)
    }

    /// The system's deadline: the close begun, the time given back now.
    private func expired(_ run: Int, close: @escaping @MainActor () -> Task<Bool, Never>) {
        guard let current = task, current.run == run else { return }
        task = nil
        lastEnding = .expired
        _ = close()
        system.end(current.id)
    }
}

/// A flag one task sets and another reads, both on the main actor.
@MainActor
private final class Flag {
    var set = false
}
