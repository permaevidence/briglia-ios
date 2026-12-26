import BrigliaLink
import XCTest

/// The app's third slice: Settings, Status and Stop from the phone (the CLI's
/// stage S8), and the lifecycle as the phone sees it (S7). The test peer
/// answers as the CLI's `PhoneLinkService` does at `2ad57185`: one
/// unnumbered `state` to the asking phone, a `result` in its numbered stream.
///
/// Pure parts first (the `state` reader, the command builder against the
/// CLI's own closed table, route changes, the request book), then the host
/// against the peer.
final class SliceThreeRemoteTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
    }

    override func tearDown() async throws {
        await phone.host.stop()
        phone = nil
        world = nil
    }

    // MARK: Helpers

    private func paired() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    private var requests: [ControlMessage] { world.act { _, assistant, _ in assistant.requests } }
    private func requests(_ type: ControlType) -> [ControlMessage] { requests.filter { $0.type == type } }
    private var remote: PhoneHost.Snapshot { get async { await phone.snapshot } }

    private func stateRead() async {
        await until("a state document arrived") { await self.phone.snapshot.remote.state != nil }
    }

    private func record(_ tag: UUID) async -> RemoteDesk.Record? {
        await phone.snapshot.remote.records.first { $0.tag == tag }
    }

    private func ask(_ ask: RemoteDesk.Ask) async -> UUID {
        let tag = UUID()
        let scope = await phone.snapshot.scope
        let asked = await phone.host.ask(ask, tag: tag, scope: scope)
        XCTAssertTrue(asked, "the request was not asked")
        return tag
    }

    private static func message(_ type: ControlType, id: String, _ members: [LinkJSON.Member]) -> ControlMessage {
        try! ControlMessage(type, [.init("id", .string(id))] + members)
    }

    private static func defaultState(id: String) -> ControlMessage {
        let sections = PeerAssistant.defaultSections()
        return message(.state, id: id, [
            .init("v", .integer(1)),
            .init("sections", .object(RemoteState.sections.compactMap { name in sections[name].map { LinkJSON.Member(name, $0) } })),
        ])
    }

    // MARK: P1 to P4. The state document

    /// S3-P1. Every member the CLI's `PhoneStateSnapshot` writes is read.
    func testStateDocumentIsReadWhole() throws {
        let state = try XCTUnwrap(RemoteState.read(Self.defaultState(id: "a1")))
        XCTAssertEqual(state.version, 1)
        let status = try XCTUnwrap(state.status)
        XCTAssertEqual(status.working, false)
        XCTAssertEqual(status.memoryUsed, 45)
        XCTAssertEqual(status.memoryLimit, 250)
        XCTAssertEqual(status.version, "0.2.87")
        XCTAssertEqual(status.route.provider, "openrouter")
        XCTAssertEqual(status.route.basis, "or-1f2e3d")
        let settings = try XCTUnwrap(state.settings)
        XCTAssertEqual(settings.keepSummaries, "10")
        XCTAssertEqual(settings.pruneBackground, true)
        XCTAssertEqual(settings.archiveInline, false)
        XCTAssertEqual(settings.webReading, "openrouter")
        XCTAssertEqual(settings.voice, "local")
        XCTAssertEqual(settings.yourName, "Alex")
        XCTAssertEqual(settings.assistantName, "Bree")
        XCTAssertEqual(state.providers?.filter(\.configured).map(\.id), ["openrouter"])
        XCTAssertEqual(state.models?.list.map(\.id), ["deepseek/deepseek-v4.1-flash-1017", "openai/gpt-6.2-sol"])
        XCTAssertEqual(state.models?.otherAllowed, true)
        XCTAssertEqual(state.hosts?.choices, ["default", "automatic"])
        XCTAssertEqual(state.hosts?.presetHost, "Together")
        XCTAssertEqual(state.assistants, [])
    }

    /// S3-P2. A section the computer left out ("too_large") is listed, not
    /// read; a member of a wrong type is absent, never guessed; another
    /// version is not read at all.
    func testOmittedSectionsAndWrongTypesAreNotGuessed() throws {
        let message = Self.message(.state, id: "a2", [
            .init("v", .integer(1)),
            .init("sections", .object([
                .init("status", .object([.init("omitted", .string("too_large"))])),
                .init("settings", .object([.init("free_search", .string("yes")), .init("helpers", .bool(false))])),
            ])),
        ])
        let state = try XCTUnwrap(RemoteState.read(message))
        XCTAssertNil(state.status)
        XCTAssertEqual(state.omitted, ["status"])
        XCTAssertNil(state.settings?.freeSearch, "a text read as a switch")
        XCTAssertEqual(state.settings?.helpers, false)
        let later = Self.message(.state, id: "a3", [.init("v", .integer(2)), .init("sections", .object([]))])
        XCTAssertNil(RemoteState.read(later), "a document of another version was read")
    }

    /// S3-P3. The memory line as the CLI writes it.
    func testMemoryGauge() {
        XCTAssertEqual(RemoteState.gauge("📊 Context: 45k/250k (18%)")?.used, 45)
        XCTAssertEqual(RemoteState.gauge("📊 Context: 1.2M/2M (60%)")?.limit, 2000)
        XCTAssertNil(RemoteState.gauge("📊 Context: —/250k")?.used ?? nil)
        XCTAssertEqual(RemoteState.gauge("📊 Context: —/250k")?.limit, 250)
        XCTAssertNil(RemoteState.gauge("something else"))
    }

    // MARK: C1 to C3. The commands: the CLI's closed table

    /// The CLI's own check, as it is at `2ad57185`
    /// (`ConversationManager+PhoneRequests.swift`, `PhoneCommandTable`):
    /// copied here so that every line the app builds is checked against
    /// what the computer accepts, and nothing else.
    private enum CLITable {
        enum Argument { case word([String]), count(ClosedRange<Int>, words: [String]), text(Int) }
        static let onOff = Argument.word(["on", "off"])
        static let entries: [(String, Bool, Argument?)] = [
            ("/prune", true, nil), ("/keepsummaries", true, .count(1...50, words: ["all"])), ("/prunebackground", true, onOff),
            ("/archiveinline", true, onOff), ("/gptpatch", true, onOff), ("/websearch", true, .word(["openai", "opencode", "openrouter"])),
            ("/freesearch", true, onOff), ("/websubagent", true, onOff), ("/subagents", true, onOff), ("/subagentmodels", true, nil),
            ("/spend", true, nil), ("/more1", true, nil), ("/more5", true, nil), ("/more10", true, nil), ("/transcribe_local", true, nil),
            ("/transcribe_openai", true, nil), ("/upgrade", true, .word(["status", "cancel"])), ("/upgradecheck", true, onOff),
            ("/restart", true, nil), ("/setname", true, .text(100)), ("/assistantname", true, .text(64)), ("/board", true, nil),
            ("/exportmind", true, .word(["lite"])), ("/rotateaffinity", true, nil), ("/unpair", false, .text(80)),
        ]

        /// The line as the table would run it, or nil (refused).
        static func check(_ line: String) -> String? {
            guard !line.isEmpty, line.utf8.count <= 512,
                  !line.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
            else { return nil }
            let word: String
            let argument: String?
            if let space = line.firstIndex(of: " ") {
                word = String(line[..<space])
                argument = String(line[line.index(after: space)...])
            } else {
                word = line
                argument = nil
            }
            guard let entry = entries.first(where: { $0.0 == word }) else { return nil }
            guard let argument else { return entry.1 ? word : nil }
            guard let rule = entry.2, !argument.isEmpty, argument == argument.trimmingCharacters(in: .whitespaces) else { return nil }
            switch rule {
            case .word(let words): return words.contains(argument.lowercased()) ? "\(word) \(argument.lowercased())" : nil
            case .count(let range, let words):
                if words.contains(argument.lowercased()) { return "\(word) \(argument.lowercased())" }
                guard argument.range(of: #"^[1-9][0-9]*$"#, options: .regularExpression) != nil, argument.count <= 3,
                      let value = Int(argument), range.contains(value) else { return nil }
                return "\(word) \(value)"
            case .text(let maximum): return argument.count <= maximum ? "\(word) \(argument)" : nil
            }
        }
    }

    /// Every command the app has, with every argument its controls send.
    private static let everyCommand: [PhoneCommand] = [
        .prune, .keepSummaries(1), .keepSummaries(10), .keepSummaries(50), .keepSummaries(nil), .pruneBackground(true),
        .pruneBackground(false), .archiveInline(true), .archiveInline(false), .gptPatch(true), .gptPatch(false),
        .webReading("openai"), .webReading("opencode"), .webReading("openrouter"), .freeSearch(true), .freeSearch(false),
        .webResearcher(true), .webResearcher(false), .helpers(true), .helpers(false), .helperModels, .spend, .moreToday(1),
        .moreToday(5), .moreToday(10), .transcribeLocal, .transcribeOpenAI, .upgrade, .upgradeStatus, .upgradeCancel,
        .updateCheck(true), .updateCheck(false), .restart,
        .board, .exportMind(lite: false), .exportMind(lite: true), .rotateAffinity, .unpair(name: "Alex's iPhone", erase: false),
        .unpair(name: "Alex's iPhone", erase: true),
    ]

    /// S3-C1. Every line the app builds is one the computer's table
    /// accepts, and runs as written.
    func testEveryCommandLineIsInTheComputersTable() throws {
        for command in Self.everyCommand {
            let line = try XCTUnwrap(command.line, "no line for \(command)")
            XCTAssertEqual(CLITable.check(line), line, "the computer would refuse or rewrite \(line)")
        }
        // Every word of the table is reachable from an app control, but the
        // name words (round 2, RR1 and RR4: never sent from the phone).
        let words = Set(Self.everyCommand.compactMap { $0.line?.split(separator: " ").first.map(String.init) })
        XCTAssertEqual(words, Set(CLITable.entries.map(\.0)).subtracting(PhoneCommand.nameWords))
        XCTAssertTrue(words.isDisjoint(with: PhoneCommand.nameWords))
    }

    /// S3-C2. An argument the table would refuse or read otherwise is not
    /// sent at all.
    func testArgumentsTheTableWouldRefuseAreNotSent() {
        for command: PhoneCommand in [
            .keepSummaries(0), .keepSummaries(51), .moreToday(2), .webReading("chatgpt"),
            .unpair(name: "--erase Alex", erase: false), .unpair(name: "", erase: true),
            .unpair(name: String(repeating: "c", count: 80), erase: true),
            // One line, no control character (K9): the only free-text
            // argument left since the rename commands were removed.
            .unpair(name: "Two\nlines", erase: false), .unpair(name: "tab\there", erase: true),
            .unpair(name: "bell\u{07}", erase: false),
            // Line and paragraph separators are newlines but not control
            // characters: only the guard's `newlines` half refuses them
            // (Codex round 1, R1). Inside the name, so no trim hides them.
            .unpair(name: "Two\u{2028}lines", erase: false), .unpair(name: "Two\u{2029}lines", erase: true),
        ] {
            XCTAssertNil(command.line, "a line was made for \(command)")
        }
    }

    /// S3-C3. "Remove and erase" is the explicit option, never the end of a
    /// name.
    func testEraseIsAnExplicitOption() {
        XCTAssertEqual(PhoneCommand.unpair(name: "Old iPhone", erase: true).line, "/unpair --erase Old iPhone")
        XCTAssertEqual(PhoneCommand.unpair(name: "Old iPhone", erase: false).line, "/unpair Old iPhone")
        XCTAssertEqual(PhoneCommand.unpair(name: "Old iPhone --erase", erase: false).line, "/unpair Old iPhone --erase")
    }

    /// S3-C4. A phone's name is sent without spaces at either end (the table
    /// refuses them), with or without the erase option. The only case of
    /// this since the rename commands went (slice 3 round 2).
    func testAnUnpairNameIsSentTrimmed() {
        XCTAssertEqual(PhoneCommand.unpair(name: "  Alex ", erase: false).line, "/unpair Alex")
        XCTAssertEqual(PhoneCommand.unpair(name: "  Alex ", erase: true).line, "/unpair --erase Alex")
    }

    // MARK: R1. A route change

    /// S3-R1. One change, and `expect` names every member of the route the
    /// screen showed; a word the computer does not take is not sent.
    func testRouteChangeCarriesTheRouteTheScreenShowed() throws {
        let route = RemoteState.Route(provider: "openrouter", server: nil, route: nil, model: "m1", effort: "high", basis: "or-9")
        let message = try XCTUnwrap(RouteChange(change: .model("m2"), expect: route).message(id: "r1"))
        XCTAssertEqual(message.type, .routeSet)
        XCTAssertEqual(message.text("model"), "m2")
        XCTAssertNil(message.text("effort"))
        let expect = try XCTUnwrap(message.value("expect"))
        XCTAssertEqual(expect.member("provider")?.stringValue, "openrouter")
        XCTAssertEqual(expect.member("model")?.stringValue, "m1")
        XCTAssertEqual(expect.member("effort")?.stringValue, "high")
        XCTAssertEqual(expect.member("basis")?.stringValue, "or-9")
        XCTAssertNil(expect.member("server"))
        XCTAssertNil(RouteChange(change: .provider("anthropic"), expect: route).message(id: "r2"))
        XCTAssertNil(RouteChange(change: .host("Fireworks"), expect: route).message(id: "r3"))
        XCTAssertNil(RouteChange(change: .model(""), expect: route).message(id: "r4"))
    }

    // MARK: D1 to D3. The request book

    /// S3-D1. A `state` is taken only as the answer to a `state_get` of this
    /// chat; an answer to an earlier ask still counts; another chat drops
    /// everything.
    func testDeskTakesOnlyItsOwnAnswers() {
        let scope = ChatScope(assistant: "aa", device: "bb", wipe: 0)
        var desk = RemoteDesk()
        desk.turn(to: scope)
        XCTAssertTrue(desk.wantsState)
        XCTAssertFalse(desk.took(state: Self.defaultState(id: "never-asked"), now: 1), "a state nobody asked for was taken")
        desk.asking("first", now: 1)
        desk.asking("second", now: 2_000)
        XCTAssertTrue(desk.took(state: Self.defaultState(id: "first"), now: 2_100))
        XCTAssertTrue(desk.report.asking, "the second ask is still open")
        XCTAssertTrue(desk.took(state: Self.defaultState(id: "second"), now: 2_200))
        XCTAssertFalse(desk.report.asking)
        XCTAssertFalse(desk.took(state: Self.defaultState(id: "first"), now: 2_300), "an answer was taken twice")
        desk.asked(.stop, id: "s1", tag: UUID(), now: 3, sent: true)
        XCTAssertTrue(desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 1)))
        XCTAssertNil(desk.report.state, "a document of the chat before a wipe is shown")
        XCTAssertTrue(desk.report.records.isEmpty, "a request of the chat before a wipe is kept")
        XCTAssertFalse(desk.took(result: Self.message(.result, id: "s1", [
            .init("ok", .bool(true)), .init("code", .string("done")), .init("lines", .array([])),
        ])), "an answer to a request of the chat before was taken")
    }

    /// S3-D2. A result's lines and the outcome may come in either order;
    /// a refusal and "not known" are kept as such.
    func testDeskSettlesFromResultAndOutcome() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asked(.command(.spend), id: "c1", tag: UUID(), now: 1, sent: true)
        desk.asked(.command(.restart), id: "c2", tag: UUID(), now: 1, sent: true)
        desk.asked(.stop, id: "c3", tag: UUID(), now: 1, sent: true)
        desk.asked(.stop, id: "c4", tag: UUID(), now: 1, sent: false)
        XCTAssertTrue(desk.took(outcome: "c1", state: "result", ok: true, code: "done"))
        XCTAssertEqual(desk.records[0].phase, .done(ok: true, code: "done", lines: nil))
        XCTAssertTrue(desk.took(result: Self.message(.result, id: "c1", [
            .init("ok", .bool(true)), .init("code", .string("done")), .init("lines", .array([.string("Today: $0.12")])),
        ])))
        XCTAssertEqual(desk.records[0].phase, .done(ok: true, code: "done", lines: ["Today: $0.12"]))
        XCTAssertTrue(desk.took(outcome: "c2", state: "uncertain", ok: nil, code: nil))
        XCTAssertEqual(desk.records[1].phase, .notKnown)
        XCTAssertFalse(desk.took(outcome: "c3", state: "in_progress", ok: nil, code: nil))
        XCTAssertEqual(desk.records[2].phase, .waiting)
        XCTAssertTrue(desk.took(outcome: "c3", state: "refused", ok: false, code: "unsupported"))
        XCTAssertEqual(desk.records[2].phase, .refused(code: "unsupported"))
        XCTAssertEqual(desk.records[3].phase, .notSent)
    }

    /// S3-D3. When the book is full the oldest finished go first; a request
    /// that waits is not dropped before them.
    func testDeskKeepsWaitingRequests() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asked(.stop, id: "waiting", tag: UUID(), now: 0, sent: true)
        for index in 0..<RemoteDesk.keep + 4 { desk.asked(.command(.spend), id: "d\(index)", tag: UUID(), now: 1, sent: false) }
        XCTAssertEqual(desk.records.count, RemoteDesk.keep)
        XCTAssertTrue(desk.records.contains { $0.id == "waiting" }, "a waiting request was dropped before finished ones")
    }

    /// The answer to a question for the `status` section alone.
    private static func taskState(id: String, _ activity: String, steps: [String] = []) -> ControlMessage {
        message(.state, id: id, [
            .init("v", .integer(1)),
            .init("sections", .object([.init("status", .object([
                .init("activity", .string(activity)), .init("steps", .array(steps.map { .string($0) })),
            ]))])),
        ])
    }

    /// A task is on the screen from the first word about it. Only what it
    /// does is asked, then once a minute in front, and the rest of the
    /// document stays. Without any answer it isn't called a task for long.
    func testDeskFollowsATaskUntilItEndsOrNobodyAnswers() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asking("document", now: 0)
        XCTAssertTrue(desk.took(state: Self.defaultState(id: "document"), now: 100))

        desk.took(working: true, now: 200_000)
        XCTAssertEqual(desk.report.state?.status?.working, true)
        XCTAssertFalse(desk.wantsState)
        XCTAssertTrue(desk.shouldAskTask(now: 200_000, inFront: false))
        desk.askingTask("t1", now: 200_000)
        XCTAssertFalse(desk.shouldAskTask(now: 202_000, inFront: true), "asked twice")
        XCTAssertTrue(desk.took(state: Self.taskState(id: "t1", "working", steps: ["Reading"]), now: 202_100))
        XCTAssertEqual(desk.report.state?.status?.steps, ["Reading"])
        XCTAssertEqual(desk.report.state?.settings?.assistantName, "Bree", "the rest of the document was dropped")

        XCTAssertFalse(desk.shouldAskTask(now: 262_000, inFront: true))
        XCTAssertFalse(desk.shouldAskTask(now: 262_100, inFront: false))
        XCTAssertTrue(desk.shouldAskTask(now: 262_100, inFront: true))
        desk.askingTask("t2", now: 262_100)
        desk.expireTask(now: 307_099)
        XCTAssertEqual(desk.report.state?.status?.working, true)
        desk.expireTask(now: 307_100)
        XCTAssertNil(desk.report.state?.status?.working, "a task nobody answers about is still shown")
        XCTAssertTrue(desk.took(state: Self.taskState(id: "t2", "working"), now: 307_200))
        XCTAssertEqual(desk.report.state?.status?.working, true)

        desk.took(working: false, now: 310_000)
        XCTAssertEqual(desk.report.state?.status?.working, false)
        XCTAssertTrue(desk.wantsState)
        XCTAssertFalse(desk.shouldAskTask(now: 400_000, inFront: true))
    }

    /// A computer that says nothing by itself when a task ends (0.2.86): its
    /// document says that one runs, and that is asked again after a while.
    func testDeskAsksAboutATaskOfAnOlderComputer() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asking("document", now: 0)
        XCTAssertTrue(desk.took(state: Self.taskState(id: "document", "working"), now: 100))
        XCTAssertFalse(desk.shouldAskTask(now: 60_000, inFront: true))
        XCTAssertTrue(desk.shouldAskTask(now: 60_100, inFront: true))
        desk.askingTask("t1", now: 60_100)
        XCTAssertTrue(desk.took(state: Self.taskState(id: "t1", "idle"), now: 60_200))
        XCTAssertEqual(desk.report.state?.status?.working, false)
    }

    /// A computer is called gone only when two questions that a relay took
    /// had their time and nothing came back, and not after a word from it.
    func testDeskCallsOnlyASilentComputerGone() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asking("document", now: 0)
        XCTAssertTrue(desk.took(state: Self.defaultState(id: "document"), now: 100))
        XCTAssertFalse(desk.shouldAskTask(now: 60_099, inFront: true))
        XCTAssertFalse(desk.shouldAskTask(now: 60_100, inFront: false), "asked behind")
        XCTAssertTrue(desk.shouldAskTask(now: 60_100, inFront: true))
        desk.askingTask("q1", now: 60_100)
        XCTAssertFalse(desk.shouldAskTask(now: 65_099, inFront: true))
        XCTAssertTrue(desk.shouldAskTask(now: 65_100, inFront: true), "one lost question was enough")
        desk.askingTask("q2", now: 65_100)
        desk.judgeSilence(now: 200_000)
        XCTAssertFalse(desk.unanswered, "no relay ever took the questions")

        // The first gets through late, the second later still.
        desk.relayTook(question: "q1", now: 200_000)
        desk.relayTook(question: "q1", now: 208_000)
        desk.judgeSilence(now: 220_000)
        XCTAssertFalse(desk.unanswered, "one question was enough")
        desk.relayTook(question: "q2", now: 220_000)
        desk.judgeSilence(now: 224_999)
        XCTAssertFalse(desk.unanswered, "the second question had no time")
        desk.judgeSilence(now: 225_000)
        XCTAssertTrue(desk.report.unanswered)
        XCTAssertTrue(desk.shouldAskTask(now: 225_000, inFront: true))
        desk.askingTask("q3", now: 225_000)
        XCTAssertFalse(desk.shouldAskTask(now: 284_999, inFront: true), "more than one question a minute")
        XCTAssertTrue(desk.shouldAskTask(now: 285_000, inFront: true))

        // Whatever arrives says that it is there.
        desk.heard(now: 290_000)
        XCTAssertFalse(desk.report.unanswered)
        XCTAssertTrue(desk.wantsState, "what changed meanwhile is not read")
    }

    /// Something the person sent has the question follow it soon. Another
    /// connection starts every wait again, and a computer that answered
    /// nothing through this connection is not called gone.
    func testDeskWaitsAgainAfterAnotherConnection() {
        func silent(_ change: (inout RemoteDesk) -> Void) -> Bool {
            var desk = RemoteDesk()
            desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
            desk.asking("document", now: 0)
            XCTAssertTrue(desk.took(state: Self.defaultState(id: "document"), now: 100))
            desk.sent(now: 2_000)
            desk.sent(now: 6_000)
            XCTAssertFalse(desk.shouldAskTask(now: 6_999, inFront: true))
            XCTAssertTrue(desk.shouldAskTask(now: 7_000, inFront: true))
            for (id, at) in [("q1", Int64(7_000)), ("q2", 12_000)] {
                desk.askingTask(id, now: at)
                desk.relayTook(question: id, now: at)
            }
            change(&desk)
            desk.judgeSilence(now: 17_000)
            return desk.unanswered
        }
        XCTAssertTrue(silent { _ in })
        XCTAssertFalse(silent { $0.waitAgain(now: 16_000) })
        XCTAssertFalse(silent { desk in
            desk.hostSessionOpened(now: 16_000)
            for id in ["q3", "q4"] {
                desk.askingTask(id, now: 1_000)
                desk.relayTook(question: id, now: 1_000)
            }
        })
    }

    // MARK: H1 to H12. The host against the peer

    /// S3-H1. Once paired and a session is open, the phone reads the
    /// computer's state by itself, once, and reports it.
    func testStateIsReadWhenTheSessionOpens() async throws {
        try await paired()
        await stateRead()
        let snapshot = await remote
        XCTAssertEqual(snapshot.remote.scope, snapshot.scope)
        XCTAssertEqual(snapshot.remote.state?.settings?.assistantName, "Bree")
        XCTAssertEqual(snapshot.remote.state?.phones?.count, 1)
        XCTAssertEqual(snapshot.remote.state?.phones?.first?.thisPhone, true)
        let asked = requests(.stateGet)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.value("sections")?.arrayValue?.compactMap(\.stringValue), RemoteState.sections)
    }

    /// S3-H2. A session that opens again (the computer restarted, the
    /// connection was lost) is a reason to read `state` again: an answer
    /// lost while relays reconnect is never waited for (the S9a note).
    func testStateIsReadAgainAfterEveryNewSession() async throws {
        try await paired()
        await stateRead()
        XCTAssertEqual(requests(.stateGet).count, 1)
        world.dropConnections()
        await until("the phone knows it is offline") { await self.phone.snapshot.relaysUp == 0 }
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("the session is open again") { await self.phone.snapshot.reconciled }
        await until("state asked again") {
            await self.phone.pass(seconds: 1)
            return self.requests(.stateGet).count >= 2
        }
    }

    /// S3-H3. A lost answer is asked for again after a while, without a
    /// new session.
    func testUnansweredStateIsAskedAgain() async throws {
        world.act { _, assistant, _ in assistant.answerRequests = false }
        try await paired()
        await until("asked once") { self.requests(.stateGet).count == 1 }
        await phone.pass(seconds: 5)
        XCTAssertEqual(requests(.stateGet).count, 1, "asked again too soon")
        await phone.pass(seconds: Double(RemoteDesk.askAgainMilliseconds) / 1000)
        await until("asked again") { self.requests(.stateGet).count == 2 }
    }

    /// S3-H4. `state_changed` makes the phone read again.
    func testStateChangedReadsAgain() async throws {
        try await paired()
        await stateRead()
        try world.act { _, assistant, now in
            var settings = assistant.stateSections["settings"]!.members!
            settings.removeAll { $0.name == "helpers" }
            settings.append(.init("helpers", .bool(false)))
            assistant.stateSections["settings"] = .object(settings)
            try assistant.stateChanged(now: now)
        }
        await phone.pass(seconds: 2)
        await until("read again, with the new value") { await self.phone.snapshot.remote.state?.settings?.helpers == false }
        XCTAssertEqual(requests(.stateGet).count, 2)
    }

    /// `status`: a task shows as soon as the computer says that it began,
    /// with what it does, and is gone as soon as it ended.
    func testATaskShowsWhenItBeginsAndGoesWhenItEnds() async throws {
        try await paired()
        await stateRead()
        func say(working: Bool, steps: [String]) throws {
            try world.act { _, assistant, now in
                var status = assistant.stateSections["status"]!.members!
                status.removeAll { $0.name == "activity" || $0.name == "steps" }
                status.append(.init("activity", .string(working ? "working" : "idle")))
                status.append(.init("steps", .array(steps.map { .string($0) })))
                assistant.stateSections["status"] = .object(status)
                try assistant.say(working: working, now: now)
            }
        }
        // The clock stands still: nothing can be asked yet.
        try say(working: true, steps: ["Reading"])
        await until("the task shows at once") { await self.phone.snapshot.remote.state?.status?.working == true }
        XCTAssertEqual(requests(.stateGet).count, 1)
        await phone.pass(seconds: 2)
        await until("what it does") { await self.phone.snapshot.remote.state?.status?.steps == ["Reading"] }
        XCTAssertEqual(requests(.stateGet).count, 2)
        XCTAssertEqual(requests(.stateGet).last?.value("sections"), .array([.string("status")]))
        let during = await remote
        XCTAssertEqual(during.remote.state?.settings?.assistantName, "Bree")

        try say(working: false, steps: [])
        await until("the task is gone at once") { await self.phone.snapshot.remote.state?.status?.working == false }
        XCTAssertEqual(requests(.stateGet).count, 2)
        await phone.pass(seconds: 2)
        await until("everything is read once more") { self.requests(.stateGet).count == 3 }
        XCTAssertEqual(requests(.stateGet).last?.value("sections")?.arrayValue?.compactMap(\.stringValue), RemoteState.sections)
    }

    /// The app stays open and Briglia is switched off: the phone says so
    /// after a while, and not any more as soon as something arrives.
    func testAComputerThatNoLongerAnswersIsNotCalledReady() async throws {
        try await paired()
        await stateRead()
        await phone.host.inFront()
        func small() -> Int { requests(.stateGet).filter { $0.value("sections") == .array([.string("status")]) }.count }

        // A computer that works for long and says nothing is asked, and
        // answers. (The clock stands still until its answer is here.)
        for turn in 1...3 {
            world.act { _, assistant, _ in
                var status = assistant.stateSections["status"]!.members!
                status.removeAll { $0.name == "activity" || $0.name == "steps" }
                status.append(.init("activity", .string("working")))
                status.append(.init("steps", .array([.string("Step \(turn)")])))
                assistant.stateSections["status"] = .object(status)
            }
            await until("asked \(turn)") {
                if small() < turn { await self.phone.pass(seconds: 20) }
                return small() >= turn
            }
            await until("answered \(turn)") { await self.phone.snapshot.remote.state?.status?.steps == ["Step \(turn)"] }
            let gone = await remote.remote.unanswered
            XCTAssertFalse(gone)
        }

        world.act { _, assistant, _ in assistant.answerRequests = false }
        let before = small()
        await until("no longer called ready") {
            await self.phone.pass(seconds: 5)
            return await self.phone.snapshot.remote.unanswered
        }
        XCTAssertGreaterThanOrEqual(small(), before + 2)
        let silent = await remote
        XCTAssertTrue(silent.reconciled && silent.relaysUp > 0, "it was the connection")

        let documents = requests(.stateGet).count - small()
        try world.act { _, assistant, now in
            assistant.answerRequests = true
            try assistant.stateChanged(now: now)
        }
        await until("there again") { await !self.phone.snapshot.remote.unanswered }
        await phone.pass(seconds: 2)
        await until("read again") { self.requests(.stateGet).count - small() > documents }
    }

    /// S3-H5. A command: the computer gets exactly the table's line, the
    /// result's lines come back on the press that asked, and the result is
    /// kept in the chat's store as a `control` row (never a message).
    func testCommandResultComesBackOnItsPress() async throws {
        try await paired()
        await stateRead()
        world.act { _, assistant, _ in assistant.resultFor = { _ in (true, "done", ["Today: $0.12", "This month: $3.40"]) } }
        let tag = await ask(.command(.spend))
        await until("answered") { await self.record(tag)?.phase != .waiting }
        let phase = await record(tag)?.phase
        XCTAssertEqual(phase, .done(ok: true, code: "done", lines: ["Today: $0.12", "This month: $3.40"]))
        XCTAssertEqual(requests(.command).compactMap { $0.text("line") }, ["/spend"])
        let rows = await phone.rows
        XCTAssertEqual(rows.filter { $0.kind == .control }.count, 1)
        XCTAssertFalse(rows.contains { $0.kind == .text }, "a result became a text of the chat")
    }

    /// S3-H6. A route change carries the route of the document the phone
    /// read; a refusal comes back as such.
    func testRouteChangeCarriesTheDocumentsRoute() async throws {
        try await paired()
        await stateRead()
        world.act { _, assistant, _ in assistant.resultFor = { _ in (false, "stale", ["Your settings were changed elsewhere."]) } }
        let state = await remote.remote.state
        let route = try XCTUnwrap(state?.settings?.route)
        let tag = await ask(.route(RouteChange(change: .effort("max"), expect: route)))
        await until("answered") { await self.record(tag)?.phase != .waiting }
        let phase = await record(tag)?.phase
        XCTAssertEqual(phase, .done(ok: false, code: "stale", lines: ["Your settings were changed elsewhere."]))
        let sent = try XCTUnwrap(requests(.routeSet).first)
        XCTAssertEqual(sent.text("effort"), "max")
        XCTAssertEqual(sent.value("expect")?.member("model")?.stringValue, "deepseek/deepseek-v4.1-flash-1017")
        XCTAssertEqual(sent.value("expect")?.member("basis")?.stringValue, "or-1f2e3d")
    }

    /// S3-H7. Stop.
    func testStop() async throws {
        try await paired()
        await stateRead()
        world.act { _, assistant, _ in assistant.resultFor = { _ in (true, "done", ["Stopped."]) } }
        let tag = await ask(.stop)
        await until("answered") { await self.record(tag)?.phase != .waiting }
        let phase = await record(tag)?.phase
        XCTAssertEqual(phase, .done(ok: true, code: "done", lines: ["Stopped."]))
        XCTAssertEqual(requests(.stop).count, 1)
    }

    /// S3-H8. A request the phone asked while it was offline, and a wipe on
    /// the computer meanwhile (the computer does not wipe while a phone's
    /// request is in progress: the CLI's blunt rule, so this is the order in
    /// which the two meet): the phone learns of the wipe when it is back,
    /// everything asked in the chat before it goes, and the request never
    /// reaches the computer (S7: nothing of an old generation is taken).
    func testWipeDropsWhatWasAskedBefore() async throws {
        try await paired()
        await stateRead()
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
        let tag = await ask(.command(.prune))
        let asked = await record(tag)?.phase
        XCTAssertEqual(asked, .waiting)
        let before = await remote.scope
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        world.setOffline(false)
        await until("the phone is in the new generation") {
            await self.phone.pass(seconds: 6)
            let snapshot = await self.phone.snapshot
            return snapshot.scope != nil && snapshot.scope != before && snapshot.reconciled && !snapshot.mustErase
        }
        let gone = await record(tag)
        XCTAssertNil(gone, "a request of the chat before the wipe is still shown")
        await phone.pass(seconds: 6)
        XCTAssertTrue(requests(.command).isEmpty, "a request of the chat before the wipe reached the computer")
        let snapshot = await remote
        XCTAssertEqual(snapshot.remote.scope, snapshot.scope)
        XCTAssertTrue(snapshot.remote.records.isEmpty)
    }

    /// S3-H9. A removal on the computer: the phone is no longer paired and
    /// reports no requests and no document.
    func testRemovalDropsEverything() async throws {
        try await paired()
        await stateRead()
        _ = await ask(.command(.spend))
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        await phone.pass(seconds: 1)
        let snapshot = await remote
        XCTAssertNil(snapshot.remote.scope)
        XCTAssertNil(snapshot.remote.state)
        XCTAssertTrue(snapshot.remote.records.isEmpty)
    }

    /// S3-H10. A `state` the phone did not ask for (an id it never used)
    /// is not taken.
    func testStateNobodyAskedForIsNotTaken() async throws {
        world.act { _, assistant, _ in assistant.answerRequests = false }
        try await paired()
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.sendState(id: "0123456789abcdef", to: device, now: now) }
        await phone.pass(seconds: 1)
        await until("counted") { await self.phone.snapshot.counted["remoteStateDropped", default: 0] >= 1 }
        let state = await remote.remote.state
        XCTAssertNil(state, "a state nobody asked for was taken")
    }

    /// S3-H11. A request for another chat than the one of this moment is
    /// not asked at all (nothing reaches the link).
    func testRequestForAnotherChatIsNotAsked() async throws {
        try await paired()
        await stateRead()
        guard let scope = await remote.scope else { return XCTFail("no chat") }
        let other = ChatScope(assistant: scope.assistant, device: scope.device, wipe: scope.wipe + 1)
        let asked = await phone.host.ask(.stop, tag: UUID(), scope: other)
        XCTAssertFalse(asked)
        await phone.pass(seconds: 1)
        XCTAssertTrue(requests(.stop).isEmpty)
        let records = await remote.remote.records
        XCTAssertTrue(records.isEmpty)
    }

    /// S3-H12. A request asked while no session is open waits in the link's
    /// file and is answered when the session opens.
    func testRequestWaitsForTheSession() async throws {
        try await paired()
        await stateRead()
        world.setOffline(true)
        world.dropConnections()
        await until("no session") { await !self.phone.snapshot.reconciled }
        let tag = await ask(.command(.restart))
        await phone.pass(seconds: 2)
        XCTAssertTrue(requests(.command).isEmpty, "a request reached the computer with no session open")
        let waiting = await record(tag)?.phase
        XCTAssertEqual(waiting, .waiting)
        world.setOffline(false)
        await until("answered after the session opened") {
            await self.phone.pass(seconds: 6)
            return await self.record(tag)?.phase != .waiting
        }
        XCTAssertEqual(requests(.command).compactMap { $0.text("line") }, ["/restart"])
    }

    /// S3-H13. After the app restarts with a request unanswered, its answer
    /// still arrives and is kept in the chat's store, and nothing in this
    /// run claims to have asked it (memory only; a stated limit).
    func testAnswerAfterAnAppRestartIsKeptNotShown() async throws {
        try await paired()
        await stateRead()
        world.act { _, assistant, _ in assistant.answerRequests = false }
        _ = await ask(.command(.exportMind(lite: false)))
        await until("the computer has it") { self.requests(.command).count == 1 }
        await phone.restart()
        await until("paired again after the restart") {
            await self.phone.pass(seconds: 6)
            return await self.phone.snapshot.reconciled
        }
        world.act { _, assistant, now in assistant.answerHeldRequests(now: now) }
        await until("the answer is in the chat's store") {
            await self.phone.pass(seconds: 2)
            return await self.phone.rows.contains { $0.kind == .control }
        }
        let records = await remote.remote.records
        XCTAssertTrue(records.isEmpty)
    }

    func testExportMindAfterRestartKeepsTheEntireControlReply() async throws {
        try await paired()
        await stateRead()
        let body = "The exported file is ready."
        world.act { _, peer, _ in
            peer.answerRequests = false
            peer.resultFor = { _ in (true, "done", [body]) }
        }
        _ = await ask(.command(.exportMind(lite: false)))
        await until("export held") { self.requests(.command).count == 1 }
        let id = try XCTUnwrap(requests(.command).first?.requestID)
        await phone.restart()
        await until("reconnected") {
            await self.phone.pass(seconds: 6)
            return await self.phone.snapshot.reconciled
        }
        world.act { _, peer, now in peer.answerHeldRequests(now: now) }
        await until("export acknowledged") {
            await self.phone.pass(seconds: 2)
            return (self.world.device?.acknowledged ?? 0) > 0
        }
        let expected = Self.message(.result, id: id, [
            .init("ok", .bool(true)), .init("code", .string("done")), .init("lines", .array([.string(body)]))
        ])
        let controls = await phone.rows.filter { $0.kind == .control }
        XCTAssertEqual(controls.count, 1)
        XCTAssertEqual(controls.first?.text, expected.encoded())
    }
}
