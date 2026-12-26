import UniformTypeIdentifiers
import XCTest

/// Build 5 (owner request of 2026-12-06), the model's side:
/// - B5-Q1…Q5: the quiet return (`ConnectionGrace.holding`);
/// - B5-T1…T6: the extra time behind (`BackgroundFlush`);
/// - B5-S1…S9: "Add to Briglia" (`SharedStaging`, `ShareIntake`, the
///   extension's `ItemLoader.choose`).
final class BuildFiveModelTests: MediaTestCase {
    // MARK: The quiet return

    /// B5-Q1. Back in front after leaving while online: for 2.5 s what was
    /// shown is held (not "Connecting…"), then "Connecting…", then the banner
    /// at 10 s as before.
    func testReturnHoldsWhatWasShownThenConnectingThenOffline() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.background(online: true, now: at(100))
        grace.observe(online: false, now: at(101))
        XCTAssertTrue(grace.holding(online: false, now: at(102)), "behind, the picture is not what was shown")
        grace.foreground(now: at(4_000))
        XCTAssertEqual(ConnectionGrace.quietSeconds, 2.5)
        XCTAssertTrue(grace.holding(online: false, now: at(4_002.4)), "\"Connecting…\" at once at the return")
        XCTAssertEqual(grace.refreshAt(online: false, now: at(4_001)), at(4_002.5), "no look at the hold's end")
        XCTAssertFalse(grace.holding(online: false, now: at(4_002.6)))
        XCTAssertTrue(isConnecting(shown(grace, online: false, 4_002.6)))
        XCTAssertEqual(grace.refreshAt(online: false, now: at(4_003)), at(4_010))
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 4_010.1)))
    }

    /// B5-Q2. A link up again within the hold ends it: nothing to hold.
    func testOnlineEndsTheHold() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.background(online: true, now: at(100))
        grace.foreground(now: at(200))
        grace.observe(online: true, now: at(200.4))
        XCTAssertFalse(grace.holding(online: true, now: at(200.5)))
        grace.observe(online: false, now: at(300))     // a drop in front
        XCTAssertFalse(grace.holding(online: false, now: at(300.1)), "a drop in front was held")
        XCTAssertTrue(isConnecting(shown(grace, online: false, 300.1)))
    }

    /// B5-Q6 (Codex round 1, finding 5). A quick return finds the connection
    /// up; the new session with the computer then drops the link for a
    /// moment: the hold goes on through it.
    func testHoldSurvivesTheReturnsOwnReconciliation() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.background(online: true, now: at(100))
        grace.foreground(now: at(106))                  // still online: the extra time kept it
        grace.observe(online: false, now: at(106.1))    // the new session is being reconciled
        XCTAssertTrue(grace.holding(online: false, now: at(107)), "\"Connecting…\" during the return's own reconciliation")
        XCTAssertEqual(grace.refreshAt(online: false, now: at(107)), at(108.5))
        grace.observe(online: true, now: at(107.2))
        XCTAssertFalse(grace.holding(online: true, now: at(107.3)))
        // A later drop with no hold running is shown as before.
        grace.observe(online: false, now: at(200))
        XCTAssertFalse(grace.holding(online: false, now: at(200.1)))
        XCTAssertTrue(isConnecting(shown(grace, online: false, 200.1)))
    }

    /// B5-Q7 (Codex round 2, finding 5). A report of the connection from before
    /// the return (still up) comes first, then the return's reconciliation
    /// drops it: the hold goes on.
    func testHoldSurvivesAnOnlineReportBeforeTheDrop() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.background(online: true, now: at(100))
        grace.foreground(now: at(106))
        grace.observe(online: true, now: at(106.05))
        grace.observe(online: false, now: at(106.1))
        XCTAssertTrue(grace.holding(online: false, now: at(107)), "\"Connecting…\" after an online report during the hold")
        XCTAssertFalse(grace.holding(online: false, now: at(108.6)), "the hold outlived its 2.5 s")
    }

    /// B5-Q3. An outage already shown when the app left is shown at once at
    /// the return: no hold (as no grace).
    func testOutageShownWhenLeftIsNotHeld() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.background(online: false, now: at(20))   // "Computer offline" was shown
        XCTAssertFalse(grace.holding(online: false, now: at(21)))
        grace.foreground(now: at(50))
        XCTAssertNil(grace.quietUntil)
        XCTAssertFalse(grace.holding(online: false, now: at(50.1)))
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 50.1)))
    }

    /// B5-Q4. A launch is not a return: "Connecting…" as before.
    func testLaunchIsNotHeld() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        XCTAssertFalse(grace.holding(online: false, now: at(0.5)))
        XCTAssertTrue(isConnecting(shown(grace, online: false, 0.5)))
    }

    /// B5-Q5. An activation without having been behind keeps what is shown.
    func testActivationWithoutBehindBeginsNoHold() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.observe(online: false, now: at(2))
        grace.foreground(now: at(3))
        XCTAssertNil(grace.quietUntil)
        XCTAssertFalse(grace.holding(online: false, now: at(3.1)))
    }

    // MARK: The extra time behind

    @MainActor
    final class FakeSystem {
        var begun = 0
        var ended: [Int] = []
        var expiry: (@MainActor () -> Void)?
        var remaining: TimeInterval = 30
        var gives = true
        var log: [String] = []
        var clock = Date(timeIntervalSince1970: 1_800_000_000)

        var system: BackgroundFlush.System {
            BackgroundFlush.System(
                begin: { [unowned self] handler in
                    guard self.gives else { return nil }
                    self.begun += 1
                    self.expiry = handler
                    self.log.append("begin")
                    return self.begun
                },
                end: { [unowned self] id in
                    self.ended.append(id)
                    self.log.append("end")
                },
                remaining: { [unowned self] in self.remaining },
                pause: { [unowned self] in
                    self.clock = self.clock.addingTimeInterval(1)
                    self.remaining -= 1
                    await Task.yield()
                },
                shortPause: { [unowned self] in
                    self.clock = self.clock.addingTimeInterval(0.1)
                    await Task.yield()
                })
        }

        /// A close begun at once ("rest", synchronously, as the app's close is
        /// begun off the main actor at once), done after `ticks` yields.
        func rest(taking ticks: Int = 0, closes: Bool = true) -> @MainActor () -> Task<Bool, Never> {
            { [unowned self] in
                self.log.append("rest")
                return Task { @MainActor in
                    for _ in 0..<ticks { await Task.yield(); self.clock = self.clock.addingTimeInterval(0.1) }
                    self.log.append("closed")
                    return closes
                }
            }
        }
    }

    @MainActor private func settle(_ flush: BackgroundFlush) async {
        for _ in 0..<400 where flush.running { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
    }

    /// B5-T1. Something still to send: the time ends after 25 s, the
    /// connections closed before the time is given back.
    @MainActor
    func testTimeEndsAfterKeepForWithTheCloseBeforeEnd() async {
        let fake = FakeSystem()
        fake.remaining = 180
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { true }, close: fake.rest())
        XCTAssertTrue(flush.running)
        await settle(flush)
        XCTAssertFalse(flush.running, "the time never ended")
        XCTAssertEqual(fake.log, ["begin", "rest", "closed", "end"], "not closed before the time was given back")
        XCTAssertEqual(flush.lastEnding, .timeUp)
        // (Codex round 2) the close is inside the 25 s, not after them.
        XCTAssertLessThanOrEqual(fake.clock.timeIntervalSince1970 - 1_800_000_000, BackgroundFlush.keepFor)
        XCTAssertGreaterThanOrEqual(fake.clock.timeIntervalSince1970 - 1_800_000_000, BackgroundFlush.keepFor - BackgroundFlush.closeWait - 1)
    }

    /// B5-T2. The system grants less: the time ends with `margin` left.
    @MainActor
    func testTimeEndsBeforeTheSystemsDeadline() async {
        let fake = FakeSystem()
        fake.remaining = 12
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { true }, close: fake.rest())
        await settle(flush)
        XCTAssertEqual(fake.log, ["begin", "rest", "closed", "end"])
        XCTAssertGreaterThanOrEqual(fake.remaining, BackgroundFlush.margin - 1, "the time was held past the margin")
    }

    /// B5-T3. A return within the time gives it back and closes nothing.
    @MainActor
    func testReturnGivesTheTimeBackWithoutClosing() async {
        let fake = FakeSystem()
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { true }, close: fake.rest())
        flush.returned()
        await settle(flush)
        XCTAssertEqual(fake.log, ["begin", "end"], "a return closed the connections")
        XCTAssertEqual(flush.lastEnding, .returned)
        XCTAssertEqual(fake.ended.count, 1, "the time was given back twice")
    }

    /// B5-T4. The system's expiry handler: the close begun, the time given
    /// back at once.
    @MainActor
    func testExpiryBeginsTheCloseAndEnds() async {
        let fake = FakeSystem()
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { true }, close: fake.rest())
        fake.expiry?()
        // (Codex round 2) begun in the expiry itself, before the time is given back.
        XCTAssertEqual(fake.log, ["begin", "rest", "end"], "the close was not begun before the time was given back")
        XCTAssertEqual(flush.lastEnding, .expired)
        await settle(flush)
        XCTAssertEqual(fake.ended.count, 1, "the time was given back twice")
    }

    /// B5-T5. No time from the system: the close is begun at once.
    @MainActor
    func testNoTimeClosesAtOnce() async {
        let fake = FakeSystem()
        fake.gives = false
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { false }, close: fake.rest())
        await settle(flush)
        XCTAssertEqual(fake.log, ["rest", "closed"])
        XCTAssertFalse(flush.running)
    }

    /// B5-T6. Behind twice without a return in between: one task.
    @MainActor
    func testSecondEnteredKeepsTheRunningTime() {
        let fake = FakeSystem()
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { true }, close: fake.rest())
        flush.entered(pending: { true }, close: fake.rest())
        XCTAssertEqual(fake.begun, 1)
        flush.returned()
    }

    /// B5-T7. Nothing waiting to be sent: the time is given back after the
    /// minimum hold (2 s), not held to 25 s (App Review: no time kept for
    /// nothing), the connections closed first.
    @MainActor
    func testNothingPendingEndsTheTimeEarly() async {
        let fake = FakeSystem()
        fake.remaining = 180
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        var waiting = true
        flush.entered(pending: { waiting }, close: fake.rest())
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(flush.running, "the time ended while something was waiting")
        waiting = false
        await settle(flush)
        XCTAssertEqual(flush.lastEnding, .idle)
        XCTAssertEqual(fake.log, ["begin", "rest", "closed", "end"])
        XCTAssertLessThan(fake.clock.timeIntervalSince1970 - 1_800_000_000, BackgroundFlush.keepFor, "held to the end with nothing to send")
        XCTAssertGreaterThanOrEqual(fake.clock.timeIntervalSince1970 - 1_800_000_000, BackgroundFlush.minimumHold)
    }

    /// B5-T8 (Codex round 1, finding 6). A close that takes a while is waited
    /// for (within `closeWait`) before the time is given back; one that takes
    /// longer does not hold the time past `closeWait`.
    @MainActor
    func testTheCloseIsWaitedForWithinCloseWait() async {
        let fake = FakeSystem()
        let flush = BackgroundFlush(system: fake.system, now: { fake.clock })
        flush.entered(pending: { false }, close: fake.rest(taking: 5))
        await settle(flush)
        XCTAssertEqual(fake.log, ["begin", "rest", "closed", "end"], "the time was given back before the close was done")
        XCTAssertEqual(flush.lastClosedInTime, true)

        let slow = FakeSystem()
        let second = BackgroundFlush(system: slow.system, now: { slow.clock })
        second.entered(pending: { false }, close: {
            slow.log.append("rest")
            return Task { try? await Task.sleep(nanoseconds: 60_000_000_000); return true }
        })
        await settle(second)
        XCTAssertFalse(second.running, "a close that never ends held the time")
        XCTAssertEqual(second.lastClosedInTime, false)
        XCTAssertEqual(slow.ended.count, 1)
    }

    // MARK: "Add to Briglia"

    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("b5-share-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        await MainActor.run { ShareIntake.forgetSeenDeletionsForTesting() }
        owedSuite = "b5-owed-" + UUID().uuidString
        ShareIntake.owedDefaults = UserDefaults(suiteName: owedSuite)!
    }

    private var owedSuite = ""

    override func tearDown() async throws {
        for folder in [root!, SharedStaging.stagedFolder(root: root)] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: owedSuite)
        ShareIntake.owedDefaults = .standard
        try await super.tearDown()
    }

    private func target(_ assistant: String = "a1", token: String = "t1") -> SharedStaging.Target {
        SharedStaging.Target(assistant: assistant, name: "Bree", token: token)
    }

    private func source(_ text: String, ext: String = "txt") throws -> URL {
        let url = root.appendingPathComponent(UUID().uuidString + "." + ext)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// B5-S1. An entry is read only once committed: its files first, the
    /// manifest last, then the rename. A draft is never an entry.
    func testOnlyCommittedEntriesAreRead() throws {
        var draft = try SharedStaging.begin(root: root)
        try draft.add(copyOf: try source("one"), name: "one.txt", kind: .file, type: UTType.plainText.identifier)
        draft.texts = ["https://example.com/a"]
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty, "a draft was read as an entry")
        try SharedStaging.commit(draft, for: target())
        let entries = SharedStaging.entries(root: root)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.entry.items.map(\.name), ["one.txt"])
        XCTAssertEqual(entries.first?.entry.texts, ["https://example.com/a"])
        XCTAssertEqual(entries.first?.entry.token, "t1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.folder.path), "the work folder outlived the commit")
    }

    /// B5-S2. A folder without its manifest is not an entry and is swept; an
    /// unfinished draft is swept only once abandoned.
    func testSweepRemovesWhatIsNotAnEntry() throws {
        let staged = SharedStaging.stagedFolder(root: root)
        try FileManager.default.createDirectory(at: staged.appendingPathComponent("orphan"), withIntermediateDirectories: true)
        let draft = try SharedStaging.begin(root: root)
        SharedStaging.sweep(root: root, now: Date())
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.appendingPathComponent("orphan").path), "a folder without a manifest stayed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.folder.path), "a draft being written was swept")
        SharedStaging.sweep(root: root, now: Date().addingTimeInterval(SharedStaging.abandonedAfter + 60))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.folder.path), "an abandoned draft stayed")
    }

    /// B5-S3. A name from another app is a name, not a path.
    func testNamesAreCleaned() {
        XCTAssertEqual(SharedStaging.cleanName("../../etc/passwd"), "passwd")
        XCTAssertEqual(SharedStaging.cleanName("a\u{0}b\nc.pdf"), "abc.pdf")
        XCTAssertEqual(SharedStaging.cleanName(".."), "file")
        XCTAssertEqual(SharedStaging.cleanName(""), "file")
        XCTAssertEqual(SharedStaging.cleanName(String(repeating: "x", count: 300)).count, 120)
    }

    @MainActor
    private func liveStore(chat: String = "chat-1", scenario: MockLink.Scenario = .idle) -> (AppStore, MockLink) {
        let link = MockLink(scenario: scenario)
        let store = AppStore(link: link, isLive: true)
        // The sample data's two assistants, both connected: both are targets.
        for assistant in store.assistants { link.chatIDsForTesting[assistant.id] = assistant.id == store.currentID ? chat : "chat-other" }
        link.onChange?()
        return (store, link)
    }

    /// B5-S4. The targets: kept while the chat is the same; a new token when
    /// it changes (a wipe, another pairing, the chat deleted on the phone),
    /// and what was staged for the old one is deleted.
    @MainActor
    func testTokenFollowsTheChatAndOldEntriesGo() throws {
        let (store, link) = liveStore()
        var tokens = ["t1", "h1", "t2", "t3"].makeIterator()
        ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! })
        let first = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        XCTAssertEqual(first.token, "t1")
        XCTAssertEqual(first.assistant, store.currentID)
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.count, 2, "both connected assistants are not targets (the picker's case)")
        let draft = try SharedStaging.begin(root: root)
        try SharedStaging.commit(draft, for: first)
        ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t1", "the token changed with the chat the same")
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1)
        // The chat is deleted on the phone.
        link.composerGenerationsForTesting[store.currentID] = 1
        link.onChange?()
        ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t2", "the token stayed after the chat was deleted")
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty, "an entry for a deleted chat stayed")
        // A wipe by the computer: another chat id.
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: SharedStaging.Target(assistant: store.currentID, name: "", token: "t2"))
        link.chatIDsForTesting[store.currentID] = "chat-2"
        link.onChange?()
        ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t3")
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty, "an entry for a wiped chat stayed")
    }

    /// B5-S5. While the chat is not known (the link cannot read its storage
    /// for a moment), nothing is written and nothing deleted.
    @MainActor
    func testUnknownChatChangesNothing() throws {
        let (store, link) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let first = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: first)
        link.chatIDsForTesting[store.currentID] = nil
        link.onChange?()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t9" })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t1")
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1, "an entry was deleted while the chat was not known")
    }

    /// B5-S10. Before the link has read its storage (at launch), or while it
    /// cannot, an empty list of assistants is not "no pairing": nothing is
    /// written and nothing deleted. Once it knows there is no pairing, what was
    /// staged goes.
    @MainActor
    func testNothingIsConcludedBeforeTheLinkKnows() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let first = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: first)
        let empty = MockLink(scenario: .unpaired)
        empty.stateKnownForTesting = false
        let launching = AppStore(link: empty, isLive: true)
        ShareIntake.publishTargets(store: launching, root: root, newToken: { "t9" })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t1", "the targets were rewritten before the link knew")
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1, "what was staged was deleted at launch")
        empty.stateKnownForTesting = true
        empty.onChange?()
        ShareIntake.publishTargets(store: launching, root: root, newToken: { "t9" })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.count, 0)
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty, "an entry stayed with no pairing at all")
    }

    /// B5-S11 (Codex round 1, finding 1). A chat deleted on the phone, a
    /// document shared after it, then the app is ended and opened again: the
    /// count of deletions starts again at 0, which is no deletion: the token
    /// stays, and the document is not deleted.
    @MainActor
    func testRestartAfterADeletionKeepsWhatWasSharedSince() throws {
        let (store, link) = liveStore()
        var tokens = ["t1", "h1", "t2", "t9"].makeIterator()
        ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! })
        link.composerGenerationsForTesting[store.currentID] = 1
        link.onChange?()
        ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! })
        let afterDeletion = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        XCTAssertEqual(afterDeletion.token, "t2")
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: afterDeletion)
        // A new run: a new link with the same pairing's chats, no deletion counted.
        ShareIntake.forgetSeenDeletionsForTesting()
        let (again, _) = liveStore()
        ShareIntake.publishTargets(store: again, root: root, newToken: { tokens.next()! })
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t2", "the restart gave the chat a new token")
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1, "the document shared after the deletion was deleted at the restart")
    }

    /// B5-S12 (finding 2). The chat changed (a wipe) and the targets cannot be
    /// rewritten (the App Group's folder cannot be written): nothing staged for
    /// the old chat reaches the new chat's composer.
    @MainActor
    func testNothingIsTakenWhenTheTargetsCannotBeVerified() throws {
        let (store, link) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let old = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        draft.texts = ["for the old chat"]
        try SharedStaging.commit(draft, for: old)
        // Only targets.json cannot be replaced (its folder is read-only); the
        // staging folder stays writable, so an entry could be claimed: only the
        // verification stands between it and the new chat's composer.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        link.chatIDsForTesting[store.currentID] = "chat-after-wipe"
        link.onChange?()
        let report = ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(report, ShareIntake.Report(), "something was taken with targets that could not be verified")
        XCTAssertEqual(store.composerText, "", "the old chat's text reached the new chat's composer")
    }

    /// B5-S13 (finding 2). An entry that cannot be claimed (its folder cannot
    /// be renamed) is not taken; once it can be, it is taken once.
    @MainActor
    func testAnEntryThatCannotBeClaimedIsNotTaken() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let target = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        draft.texts = ["once"]
        try SharedStaging.commit(draft, for: target)
        let staged = SharedStaging.stagedFolder(root: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staged.path)
        XCTAssertEqual(ShareIntake.takeIn(store: store, root: root).texts, 0, "an entry that could not be claimed was taken")
        XCTAssertEqual(store.composerText, "")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        XCTAssertEqual(ShareIntake.takeIn(store: store, root: root).texts, 1)
        XCTAssertEqual(ShareIntake.takeIn(store: store, root: root).texts, 0, "taken twice")
        XCTAssertEqual(store.composerText, "once")
    }

    // MARK: A recording whose chat was left

    @MainActor
    private func recordAndLeave(_ store: AppStore) throws -> (note: PickedFile, first: Assistant, other: Assistant) {
        let note = PickedFile(data: Data([7, 8]), name: VoicePolicy.fileName, mime: VoicePolicy.mimeType, kind: .voice)
        let first = try XCTUnwrap(store.current)
        let other = try XCTUnwrap(store.assistants.first { $0.id != first.id })
        let origin = store.beginRecording()
        store.isRecording = true
        XCTAssertTrue(store.selectChat(store.captureChat(other.id)))
        store.keepRecording(note, origin: origin)
        return (note, first, other)
    }

    /// It waits in its own chat, once, also after a restart, and goes only
    /// when it is sent there.
    @MainActor
    func testARecordingWhoseChatWasLeftWaitsThereAndOutlivesARestart() throws {
        SharedStaging.rootOverride = root
        defer { SharedStaging.rootOverride = nil }
        let (store, link) = liveStore()
        let sent = link.messages(for: store.currentID).count
        let (note, first, other) = try recordAndLeave(store)
        XCTAssertNil(store.voiceOrigin)
        XCTAssertNil(store.notice, "the recording was given up")
        XCTAssertEqual(store.composer, ComposerState(), "the other chat got the recording")
        XCTAssertFalse(link.composer(for: first.id).recording)
        XCTAssertEqual(link.composer(for: first.id).files.map(\.id), [note.id])
        XCTAssertTrue(store.selectChat(store.captureChat(first.id)))
        ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(store.composerFiles.map(\.id), [note.id], "shown twice")
        XCTAssertEqual(link.messages(for: first.id).count, sent, "sent without the user")

        // A restart, twice: it is not used up by being shown.
        for _ in 0..<2 {
            let (again, link) = liveStore()
            XCTAssertTrue(again.selectChat(again.captureChat(other.id)))
            ShareIntake.takeIn(store: again, root: root)
            XCTAssertTrue(again.composerFiles.isEmpty, "offered in the other chat")
            XCTAssertTrue(again.selectChat(again.captureChat(first.id)))
            ShareIntake.takeIn(store: again, root: root)
            XCTAssertEqual(again.composerFiles.map(\.id), [note.id])
            XCTAssertEqual(again.composerFiles.map(\.kind), [.voice])
            XCTAssertEqual(link.messages(for: first.id).count, sent)
        }
        let (last, _) = liveStore()
        ShareIntake.takeIn(store: last, root: root)
        last.sendComposed()
        ShareIntake.takeIn(store: last, root: root)
        XCTAssertTrue(last.composerFiles.isEmpty, "offered again after it was sent")
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty)
    }

    /// Sent, and the chat does not have it yet: it is not offered meanwhile,
    /// and it is again if it was not taken or the app ended first.
    @MainActor
    func testAKeptRecordingIsNotLostBetweenSendAndTheChat() throws {
        SharedStaging.rootOverride = root
        defer { SharedStaging.rootOverride = nil }
        let (store, link) = liveStore()
        let (note, first, _) = try recordAndLeave(store)
        XCTAssertTrue(store.selectChat(store.captureChat(first.id)))
        link.holdsFilesForTesting = true
        store.sendComposed()
        ShareIntake.takeIn(store: store, root: root)
        XCTAssertTrue(store.composerFiles.isEmpty, "offered while it is being sent")
        let (again, _) = liveStore()
        ShareIntake.takeIn(store: again, root: root)
        XCTAssertEqual(again.composerFiles.map(\.id), [note.id], "lost with the app")
        link.leavingForTesting = []
        store.composerText = "typed meanwhile"
        ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(store.composerFiles.map(\.id), [note.id], "not given back")
        XCTAssertEqual(store.composerText, "typed meanwhile")
    }

    /// Without a connection a voice note can come back to the composer: it is
    /// also kept for a restart. With one nothing is stored.
    @MainActor
    func testAVoiceNoteSentWithoutAConnectionOutlivesARestart() throws {
        SharedStaging.rootOverride = root
        defer { SharedStaging.rootOverride = nil }
        let note = PickedFile(data: Data([7, 8]), name: VoicePolicy.fileName, mime: VoicePolicy.mimeType, kind: .voice)
        let (online, _) = liveStore()
        online.keepWhileOffline(note, origin: online.beginRecording())
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty)

        let (store, _) = liveStore(scenario: .offline)
        let chat = store.currentID
        let origin = store.beginRecording()
        store.keepWhileOffline(note, origin: origin)
        XCTAssertTrue(store.finishRecording(note, origin: origin))
        let (again, _) = liveStore()
        XCTAssertEqual(again.currentID, chat)
        ShareIntake.takeIn(store: again, root: root)
        XCTAssertEqual(again.composerFiles.map(\.id), [note.id], "lost with the app")
        XCTAssertEqual(again.composerFiles.map(\.kind), [.voice])
    }

    /// Taken out of the composer, or its chat erased: it is gone.
    @MainActor
    func testAKeptRecordingGoesWhenRemovedAndWithItsChat() throws {
        SharedStaging.rootOverride = root
        defer { SharedStaging.rootOverride = nil }
        let (store, _) = liveStore()
        let (note, first, _) = try recordAndLeave(store)
        XCTAssertTrue(store.selectChat(store.captureChat(first.id)))
        store.detach(note.id)
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty, "a removed voice note was kept")

        _ = try recordAndLeave(store)
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1)
        let (wiped, _) = liveStore(chat: "chat-after-wipe")
        ShareIntake.takeIn(store: wiped, root: root)
        XCTAssertTrue(wiped.composerFiles.isEmpty, "a voice note of an erased chat reached the next one")
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty)
    }

    /// B5-S14 (Codex round 1). Text longer than an entry keeps is shortened,
    /// and that is known (the sheet says so).
    func testLongTextIsShortenedAndSaid() throws {
        let long = String(repeating: "x", count: SharedStaging.maximumTextBytes + 10)
        XCTAssertTrue(SharedStaging.textIsShortened([long]))
        XCTAssertFalse(SharedStaging.textIsShortened(["short"]))
        var draft = try SharedStaging.begin(root: root)
        draft.texts = [long]
        try SharedStaging.commit(draft, for: target())
        XCTAssertEqual(SharedStaging.entries(root: root).first?.entry.texts.joined().utf8.count, SharedStaging.maximumTextBytes)
        // (Codex round 2) never cut inside a character: 63,999 bytes, then "é" (2 bytes).
        let edge = String(repeating: "x", count: SharedStaging.maximumTextBytes - 1) + "é" + "more"
        let cut = SharedStaging.prefix(edge, bytes: SharedStaging.maximumTextBytes)
        XCTAssertEqual(cut.utf8.count, SharedStaging.maximumTextBytes - 1, "cut inside a character")
        XCTAssertFalse(cut.contains("\u{FFFD}"))
    }

    /// B5-S15 (Codex round 2, finding 1). "Delete this chat" while the App
    /// Group cannot be written, then a restart: what was staged before the
    /// deletion never reaches the empty chat (the new token was owed,
    /// durably, and is given at the next launch).
    @MainActor
    func testADeletionWhoseTokenWasNotWrittenIsOwedAcrossARestart() throws {
        let (store, link) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let before = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        draft.texts = ["before the deletion"]
        try SharedStaging.commit(draft, for: before)
        for folder in [SharedStaging.stagedFolder(root: root), root!] {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        }
        ShareIntake.noteDeletion(of: store.currentID)     // AppStore.deleteChat
        link.composerGenerationsForTesting[store.currentID] = 1
        link.onChange?()
        XCTAssertFalse(ShareIntake.publishTargets(store: store, root: root, newToken: { "t2" }))
        // A new run, the App Group writable again.
        for folder in [SharedStaging.stagedFolder(root: root), root!] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
        ShareIntake.forgetSeenDeletionsForTesting()
        let (again, _) = liveStore()
        let report = ShareIntake.takeIn(store: again, root: root)
        XCTAssertEqual(report.texts, 0, "what was staged before the deletion reached the chat after it")
        XCTAssertEqual(again.composerText, "")
        XCTAssertNotEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t1", "the owed token was not given")
        XCTAssertTrue(ShareIntake.owedRotations().isEmpty, "the owed token stayed owed once given")
    }

    /// B5-S18 (Codex round 2, finding 1). "Delete this chat" owes the chat a
    /// new token durably, before anything else happens.
    @MainActor
    func testDeleteChatOwesANewToken() throws {
        let (store, _) = liveStore()
        XCTAssertTrue(ShareIntake.owedRotations().isEmpty)
        XCTAssertTrue(store.deleteChat(store.target))
        XCTAssertEqual(ShareIntake.owedRotations(), [store.currentID], "the deletion was not noted")
    }

    /// B5-S19 (Codex round 3, finding 1). A rotation whose new token reached the
    /// disk though it could not be read back (owed, with its token): the retry
    /// keeps that token, so what was staged under it meanwhile stays.
    @MainActor
    func testARetriedRotationKeepsItsToken() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        ShareIntake.noteDeletion(of: store.currentID)
        var owed = ShareIntake.owedTokens()
        owed[store.currentID] = ShareIntake.OwedToken(token: "t2", chat: try XCTUnwrap(store.chatKey(of: store.currentID)))
        ShareIntake.saveOwed(owed)
        // The write of t2 took effect; its reading back failed (not seen here).
        var written = try XCTUnwrap(SharedStaging.readTargets(root: root))
        written.targets[0].token = "t2"
        try SharedStaging.writeTargets(written, root: root)
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: written.targets[0])
        XCTAssertTrue(ShareIntake.publishTargets(store: store, root: root, newToken: { "t9" }))
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t2", "the retry chose another token")
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1, "what was staged under the retried token was deleted")
        XCTAssertTrue(ShareIntake.owedRotations().isEmpty)
    }

    /// B5-S22 (Codex round 4, finding 1). "Delete this chat", the new token's
    /// write fails, then a retry in the same run: the retry writes the token
    /// chosen for that deletion, not another one (what was staged under it
    /// meanwhile stays valid).
    @MainActor
    func testARetryInTheSameRunKeepsTheChosenToken() throws {
        let (store, link) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        XCTAssertTrue(store.deleteChat(store.target))
        link.composerGenerationsForTesting[store.currentID] = 1
        link.onChange?()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        var tokens = ["t2", "t3", "t4"].makeIterator()
        XCTAssertFalse(ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! }))
        XCTAssertEqual(ShareIntake.owedTokens()[store.currentID]?.token, "t2", "no token was chosen for the deletion")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertTrue(ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! }))
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t2", "the retry in the same run chose another token")
        XCTAssertTrue(ShareIntake.owedRotations().isEmpty)
        // A second "Delete this chat" asks for yet another token.
        XCTAssertTrue(store.deleteChat(store.target))
        link.composerGenerationsForTesting[store.currentID] = 2
        link.onChange?()
        XCTAssertTrue(ShareIntake.publishTargets(store: store, root: root, newToken: { tokens.next()! }))
        XCTAssertNotEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t2", "a second deletion kept the first one's token")
    }

    /// B5-S23 (Codex round 4, a regression of round 3). A token chosen for an
    /// owed rotation of one chat is not given to another chat of the same
    /// assistant (a wipe meanwhile, then a restart): what was staged under it
    /// does not reach the new chat.
    @MainActor
    func testAnOwedTokenIsBoundToItsChat() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        var owed = ShareIntake.owedTokens()
        owed[store.currentID] = ShareIntake.OwedToken(token: "t2", chat: try XCTUnwrap(store.chatKey(of: store.currentID)))
        ShareIntake.saveOwed(owed)
        var written = try XCTUnwrap(SharedStaging.readTargets(root: root))
        written.targets[0].token = "t2"
        try SharedStaging.writeTargets(written, root: root)
        var draft = try SharedStaging.begin(root: root)
        draft.texts = ["for chat-1"]
        try SharedStaging.commit(draft, for: written.targets[0])
        // A new run, the computer having wiped the chat: chat-2.
        ShareIntake.forgetSeenDeletionsForTesting()
        let (again, _) = liveStore(chat: "chat-2")
        let report = ShareIntake.takeIn(store: again, root: root)
        XCTAssertEqual(report.texts, 0, "a text staged for the chat before the wipe reached the chat after it")
        XCTAssertNotEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t2", "the other chat's token was given to the new chat")
    }

    /// B5-S24 (Codex round 4, a regression of round 3). A deletion owed in the
    /// earlier form (a list of assistants, written by the round before) is
    /// still owed: the chat gets a new token, and what was staged before goes.
    @MainActor
    func testADeletionOwedInTheEarlierFormIsStillOwed() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let before = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        draft.texts = ["before the deletion"]
        try SharedStaging.commit(draft, for: before)
        ShareIntake.owedDefaults.set([store.currentID], forKey: ShareIntake.owedKey)
        ShareIntake.forgetSeenDeletionsForTesting()
        let (again, _) = liveStore()
        XCTAssertEqual(ShareIntake.takeIn(store: again, root: root).texts, 0, "a deletion owed in the earlier form was forgotten")
        XCTAssertNotEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t1")
        XCTAssertTrue(ShareIntake.owedRotations().isEmpty)
    }

    /// B5-S20 (Codex round 3, finding 2). An entry whose manifest is there and
    /// cannot be read now is kept, not swept.
    @MainActor
    func testAnUnreadableManifestIsKept() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let target = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: target)
        let folder = try XCTUnwrap(SharedStaging.entries(root: root).first?.folder)
        let manifest = folder.appendingPathComponent("entry.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path) }
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "an entry with an unreadable manifest was swept")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path)
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1)
    }

    /// B5-S21 (Codex round 3, finding 2). An entry taken into the composer whose
    /// folder could not be removed is never taken again.
    @MainActor
    func testATakenEntryIsNotTakenAgainWhenItsFolderStays() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let target = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        draft.texts = ["once"]
        try SharedStaging.commit(draft, for: target)
        let folder = try XCTUnwrap(SharedStaging.entries(root: root).first?.folder)
        // Its contents cannot be removed: the folder stays after the intake.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        let first = ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(first.texts, 1)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: SharedStaging.stagedFolder(root: root).path)) ?? []
        XCTAssertFalse(left.isEmpty, "the test's folder was removed after all")
        for name in left {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: SharedStaging.stagedFolder(root: root).appendingPathComponent(name).path)
        }
        // The sweep removes it (taken), rather than offer it again.
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let swept = (try? FileManager.default.contentsOfDirectory(atPath: SharedStaging.stagedFolder(root: root).path)) ?? []
        XCTAssertEqual(swept, [], "the sweep offered a taken entry again")
        let second = ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(second.texts, 0, "an entry was taken twice")
        XCTAssertEqual(store.composerText, "once")
        let after = (try? FileManager.default.contentsOfDirectory(atPath: SharedStaging.stagedFolder(root: root).path)) ?? []
        XCTAssertEqual(after, [], "the taken entry's folder was not removed once it could be")
        XCTAssertTrue(ShareIntake.takenEntries().isEmpty, "the note outlived the folder")
    }

    /// B5-S16 (Codex round 2, finding 2). `targets.json` there and not readable:
    /// nothing is replaced and nothing deleted (a missing file is a first launch;
    /// an unreadable one is not).
    @MainActor
    func testUnreadableTargetsConcludeNothing() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let target = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        try SharedStaging.commit(try SharedStaging.begin(root: root), for: target)
        let file = root.appendingPathComponent("targets.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        XCTAssertEqual(SharedStaging.loadTargets(root: root), .unreadable)
        XCTAssertFalse(ShareIntake.publishTargets(store: store, root: root, newToken: { "t9" }))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(SharedStaging.readTargets(root: root)?.targets.first?.token, "t1", "unreadable targets were replaced")
        XCTAssertEqual(SharedStaging.entries(root: root).count, 1, "an entry was deleted against unreadable targets")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(SharedStaging.loadTargets(root: root), .missing)
    }

    /// B5-S17 (Codex round 2, finding 2). An app ended after claiming an entry
    /// and before its items reached the composer: the entry is offered again
    /// at the next intake (what was already moved out is skipped).
    @MainActor
    func testAnInterruptedClaimIsOfferedAgain() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let target = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        try draft.add(copyOf: try source("one"), name: "one.txt", kind: .file, type: nil)
        try draft.add(copyOf: try source("two"), name: "two.txt", kind: .file, type: nil)
        try SharedStaging.commit(draft, for: target)
        let folder = try XCTUnwrap(SharedStaging.entries(root: root).first)
        let claimed = try XCTUnwrap(SharedStaging.claim(folder.folder, id: folder.entry.id))
        try FileManager.default.removeItem(at: claimed.appendingPathComponent("item-0"))  // moved out before the end
        // A new run.
        ShareIntake.forgetSeenDeletionsForTesting()
        let (again, _) = liveStore()
        let report = ShareIntake.takeIn(store: again, root: root)
        XCTAssertEqual(report.files, 1, "the claimed entry was not offered again")
        XCTAssertEqual(again.composer.files.map(\.name), ["two.txt"])
        XCTAssertEqual(report.refused, 0, "a file moved out before the end was counted as refused")
    }

    /// B5-S6. An entry for the chat on the screen goes into its composer (a
    /// file, the texts) and is deleted; one with an old token is deleted and
    /// not taken.
    @MainActor
    func testTakeInFillsTheComposerAndDeletesTheEntry() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let current = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var stale = try SharedStaging.begin(root: root)
        try stale.add(copyOf: try source("stale"), name: "stale.txt", kind: .file, type: nil)
        stale.texts = ["stale text"]
        try SharedStaging.commit(stale, for: SharedStaging.Target(assistant: current.assistant, name: "", token: "old"))
        var draft = try SharedStaging.begin(root: root)
        try draft.add(copyOf: try source("report"), name: "report.txt", kind: .file, type: UTType.plainText.identifier)
        draft.texts = ["https://example.com/x", "look"]
        try SharedStaging.commit(draft, for: current)
        store.composerText = "typed"
        let report = ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(report.files, 1)
        XCTAssertEqual(report.texts, 2)
        XCTAssertEqual(store.composer.files.map(\.name), ["report.txt"], "the shared file is not in the composer (or the stale one is)")
        XCTAssertEqual(store.composerText, "typed\nhttps://example.com/x\nlook")
        XCTAssertTrue(SharedStaging.entries(root: root).isEmpty, "an entry stayed after it was taken")
        // (Codex round 2) nothing at all left in the staging folder: no claimed folder either.
        let left = (try? FileManager.default.contentsOfDirectory(atPath: SharedStaging.stagedFolder(root: root).path)) ?? []
        XCTAssertEqual(left, [], "the staging folder still holds \(left)")
        XCTAssertTrue(store.messages.allSatisfy { $0.text != "look" }, "something was sent")
    }

    /// B5-S7. Ten files at most: the rest is counted, not added.
    @MainActor
    func testTakeInStopsAtTenFiles() throws {
        let (store, _) = liveStore()
        ShareIntake.publishTargets(store: store, root: root, newToken: { "t1" })
        let current = try XCTUnwrap(SharedStaging.readTargets(root: root)?.targets.first)
        var draft = try SharedStaging.begin(root: root)
        for index in 0..<12 { try draft.add(copyOf: try source("f\(index)"), name: "f\(index).txt", kind: .file, type: nil) }
        try SharedStaging.commit(draft, for: current)
        let report = ShareIntake.takeIn(store: store, root: root)
        XCTAssertEqual(report.files, 10)
        XCTAssertEqual(report.notAdded, 2)
        XCTAssertEqual(store.composer.files.count, 10)
    }

    /// B5-S8. A plain file over 50 MB is refused (not read).
    @MainActor
    func testTakeInRefusesAFileOver50MB() throws {
        let (store, _) = liveStore()
        let big = root.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(PickedFile.maximumBytes + 1))
        try handle.close()
        XCTAssertEqual(ShareIntake.add(fileAt: big, name: "big.bin", kind: .file, type: nil, store: store), .refused)
        XCTAssertTrue(store.composer.files.isEmpty)
    }

    /// B5-S9. What the extension takes each shared item as.
    func testItemChoice() {
        XCTAssertEqual(ItemLoader.choose([.quickTimeMovie, .jpeg]), .movie(.quickTimeMovie))
        XCTAssertEqual(ItemLoader.choose([.heic]), .image(.heic))
        XCTAssertEqual(ItemLoader.choose([.fileURL, .pdf]), .fileURL)
        XCTAssertEqual(ItemLoader.choose([.url]), .webURL)
        XCTAssertEqual(ItemLoader.choose([.plainText]), .text)
        XCTAssertEqual(ItemLoader.choose([.pdf]), .data(.pdf))
        XCTAssertNil(ItemLoader.choose([]))
        XCTAssertEqual(ShareIntake.kind(of: .mpeg4Movie), .video)
        XCTAssertEqual(ShareIntake.kind(of: .png), .photo)
        XCTAssertEqual(ShareIntake.kind(of: .mp3), .file, "a sound file was taken as a video")
        XCTAssertEqual(ShareIntake.kind(of: .pdf), .file)
    }
}
