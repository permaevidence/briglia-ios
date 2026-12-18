import AVFoundation
import Foundation
import Observation

/// (Media slice) Voice notes play in
/// their bubble, as on WhatsApp and Telegram: one at a time, with a position
/// that can be dragged, elapsed and total time.
///
/// A note is played from memory: an Ogg Opus note is decoded into a WAV in
/// memory (`VoiceCoding`), any other audio (a voice note the computer sent
/// in another format) is played as it is kept. Nothing of it is written to
/// a file, so the vault's own rules (its erase, its sweeps) are the only
/// ones there are; the sound goes when the note stops.

/// What plays one note (an `AVAudioPlayer` in the app, a fake in the tests).
protocol VoiceOutput: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    @discardableResult func play() -> Bool
    func pause()
    func stop()
    /// Called once when the note has played to its end.
    var onFinish: (() -> Void)? { get set }
}

@Observable
@MainActor
final class VoicePlayer {
    enum Phase: Equatable { case playing, paused }

    /// The note being played or paused (its kept file's path), nil: none.
    private(set) var current: String?
    private(set) var phase: Phase?
    /// Seconds into the current note.
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// The last note that could not be played (its path).
    var failed: String?

    @ObservationIgnored private var output: VoiceOutput?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private let open: (URL) throws -> VoiceOutput
    @ObservationIgnored private let session: (Bool) -> Void
    @ObservationIgnored private let ticks: Bool
    @ObservationIgnored private let notifications: NotificationCenter
    @ObservationIgnored private var idleTimer: VoiceIdleTimer?
    @ObservationIgnored private var displayActive = false
    @ObservationIgnored private var display: VoiceIdleTimer.Playback?

    nonisolated init(open: @escaping (URL) throws -> VoiceOutput = VoicePlayer.liveOutput,
                     session: @escaping (Bool) -> Void = VoicePlayer.liveSession, ticks: Bool = true,
                     notifications: NotificationCenter = .default) {
        self.open = open
        self.session = session
        self.ticks = ticks
        self.notifications = notifications
    }

    /// Only a live chat supplies the application's timer. The output may
    /// have stopped while ticks were suspended in the background.
    func setDisplayActive(_ active: Bool, timer: VoiceIdleTimer) {
        idleTimer = timer
        displayActive = active
        display?.setActive(active && output?.isPlaying == true)
    }

    func isCurrent(_ url: URL) -> Bool { current == url.path }

    /// Play or pause `url`'s note; another note playing stops first.
    func toggle(_ url: URL) {
        let key = url.path
        if current == key, let output {
            if phase == .playing {
                output.pause()
                phase = .paused
                endPlayback()
            } else {
                resume(output)
            }
            return
        }
        guard let output = load(url) else { return }
        resume(output)
    }

    /// Moves `url`'s note to `time` (a drag of its bar); a note not playing
    /// is made the current one, paused there.
    func seek(_ url: URL, to time: TimeInterval) {
        if current != url.path {
            guard load(url) != nil else { return }
        }
        guard let output else { return }
        let clamped = max(0, min(time, output.duration))
        output.currentTime = clamped
        position = clamped
    }

    /// Stops the note playing or paused, if any.
    func stop() {
        endPlayback()
        let had = output != nil
        output?.onFinish = nil
        output?.stop()
        output = nil
        current = nil
        phase = nil
        position = 0
        duration = 0
        if had { session(false) }
    }

    /// The notes on the screen (their paths): a current note not among
    /// them (its chat left, deleted, another chat shown) stops.
    func keep(only keys: Set<String>) {
        if let current, !keys.contains(current) { stop() }
    }

    /// Reads the output's position (every tenth of a second while playing;
    /// the tests call it themselves). A note the system paused (a call, the
    /// route lost) is shown paused.
    func tick() {
        guard let output else { return }
        position = output.currentTime
        if phase == .playing, !output.isPlaying {
            phase = .paused
            endPlayback()
        }
    }

    private func load(_ url: URL) -> VoiceOutput? {
        stop()
        let key = url.path
        do {
            let output = try open(url)
            output.onFinish = { [weak self, weak output] in
                MainActor.assumeIsolated {
                    // The same path may already have been opened again.
                    guard let output, self?.output === output else { return }
                    self?.finished(key)
                }
            }
            self.output = output
            current = key
            duration = output.duration
            position = 0
            phase = .paused
            failed = nil
            return output
        } catch {
            failed = key
            return nil
        }
    }

    private func resume(_ output: VoiceOutput) {
        session(true)
        guard output.play() else {
            failed = current
            stop()
            return
        }
        phase = .playing
        if let idleTimer {
            display = VoiceIdleTimer.Playback(timer: idleTimer, notifications: notifications)
            display?.setActive(displayActive && output.isPlaying)
        }
        startTicker()
    }

    /// Played to its end: the note is no longer current (its bar back at
    /// the start, as on WhatsApp).
    private func finished(_ key: String) {
        guard current == key else { return }
        stop()
    }

    private func startTicker() {
        guard ticks else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.ticker === timer else { timer.invalidate(); return }
                self.tick()
            }
        }
    }

    private func endPlayback() {
        ticker?.invalidate()
        ticker = nil
        display?.end()
        display = nil
    }

    // MARK: The app's output and audio session

    /// The kept file as an `AVAudioPlayer` playing from memory.
    nonisolated static func liveOutput(_ url: URL) throws -> VoiceOutput {
        try PlayerOutput(data: VoiceCoding.playable(Data(contentsOf: url)))
    }

    /// Playback through the speaker; like WhatsApp, a note the user chose to
    /// play is heard with the ring switch on silent (`.playback`), and other
    /// audio is told when it may resume.
    nonisolated static func liveSession(_ active: Bool) {
        let session = AVAudioSession.sharedInstance()
        if active {
            try? session.setCategory(.playback, mode: .spokenAudio)
            try? session.setActive(true)
        } else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// `AVAudioPlayer` as a `VoiceOutput`.
final class PlayerOutput: NSObject, VoiceOutput, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    var onFinish: (() -> Void)?

    init(data: Data) throws {
        player = try AVAudioPlayer(data: data)
        super.init()
        player.delegate = self
        player.prepareToPlay()
    }

    var duration: TimeInterval { player.duration }
    var currentTime: TimeInterval {
        get { player.currentTime }
        set { player.currentTime = newValue }
    }
    var isPlaying: Bool { player.isPlaying }
    func play() -> Bool { player.play() }
    func pause() { player.pause() }
    func stop() { player.stop() }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in self?.onFinish?() }
    }
}

extension VoiceCoding {
    /// What `AVAudioPlayer` can play of a kept voice note: an Ogg Opus note
    /// decoded into a WAV in memory, any other audio as it is.
    static func playable(_ data: Data) throws -> Data {
        guard data.starts(with: Array("OggS".utf8)) else { return data }
        return wav(try decode(data))
    }

    /// A kept note's length in seconds (shown before it plays): an Ogg Opus
    /// note's from its last page, any other audio's from its file.
    static func length(of url: URL) async -> TimeInterval? {
        if let data = try? Data(contentsOf: url, options: .alwaysMapped), data.starts(with: Array("OggS".utf8)) {
            return OggOpusReader.duration(of: data)
        }
        guard let duration = try? await AVURLAsset(url: url).load(.duration), duration.isNumeric else { return nil }
        return duration.seconds
    }
}
