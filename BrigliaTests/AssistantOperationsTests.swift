import BrigliaLink
import XCTest

/// The real phone actor, SQLite journal, Link streams and in-memory relay.
/// No timer, external relay or UI is needed.
final class AssistantOperationsTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var host: PhoneHost!
    private var main: AssistantIdentity!
    private var other: PeerAssistant!
    private var extra: AssistantIdentity!
    private var directory: ComputerDirectory!
    private var picker: PickerSnapshot!

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
        host = makeHost(phone)
        other = world.addAssistant(name: "Work")
        let computer = world.act { _, peer, _ in peer.publicKey }
        main = try AssistantIdentity(id: "default", generation: "one", key: computer)
        extra = try AssistantIdentity(id: "work", generation: "two", key: other.publicKey)
        directory = try ComputerDirectory(computer: computer, revision: 3, name: "Desktop", reason: nil, entries: [
            .init(identity: main, character: .bree, name: "Bree", state: .free),
            .init(identity: extra, character: .ginger, name: "Work", state: .free)
        ])
        picker = try snapshot(for: main)
    }

    override func tearDown() async throws {
        await host.stop()
        host = nil
        phone = nil
        world = nil
    }

    private func makeHost(_ phone: TestPhone, slot: LinkSlot = .legacy) -> PhoneHost {
        var config = PhoneHost.Configuration()
        config.slot = slot
        config.runsTicker = false
        config.assistantDiscovery = true
        let store = SQLiteChatStore(url: phone.directory.appendingPathComponent("operations.sqlite"), clock: world.clock)
        return PhoneHost(keys: phone.keys, storage: MemoryLinkStorage(disk: phone.disk), chat: store,
                         factory: world.factory, clock: world.clock, configuration: config) { [recorder = phone.recorder] in
            recorder.take($0)
        }
    }

    private func snapshot(for target: AssistantIdentity) throws -> PickerSnapshot {
        let context = try PickerBasis(computer: directory.computer, target: target, basis: String(repeating: "a", count: 64))
        let model = try PickerModel(id: "vendor/current", label: "Current", efforts: [.high], defaultEffort: .high, host: .automatic)
        let provider = try PickerProvider(id: "openrouter", label: "OpenRouter", model: model.id, effort: .high, models: [model])
        return try PickerSnapshot(context: context, providers: [provider], active: provider.id)
    }

    private var report: AssistantDesk.Report { phone.recorder.snapshot.remote.operations }
    private var commands: [ControlMessage] { world.act { _, peer, _ in peer.requests.filter { $0.has("operation") } } }
    private var reads: [ControlMessage] {
        world.act { _, peer, _ in peer.requests.filter { $0.type == .stateGet && $0.has("caps") } }
    }

    private func pair(legacy: Bool = false) async throws {
        if !legacy {
            world.act { _, peer, _ in
                peer.stateSections["assistants"] = .object([.init("computer", self.directory.json)])
                peer.stateSections["providers"] = .object([.init("picker", self.picker.json)])
            }
        }
        await host.start()
        XCTAssertTrue(reads.isEmpty)
        try await host.pair(payload: world.offer())
        await until("both opt-ins answered") {
            self.report.access != nil && !self.report.refreshing && self.phone.recorder.snapshot.remote.state != nil
        }
        XCTAssertEqual(reads.count, 2)
        if !legacy {
            XCTAssertTrue(report.directory == directory)
            XCTAssertTrue(report.picker == picker)
        }
    }

    private func perform(_ intent: AssistantDesk.Intent, access: AssistantDesk.Access? = nil) async throws -> Bool {
        let current = try XCTUnwrap(access ?? report.access)
        return await host.assistantIntent(intent, using: current, ticket: PairingTicket()) == .admitted
    }

    private func rename(id: String = "rename") throws -> AssistantOperation {
        try AssistantOperation(operationID: id, computer: directory.computer, target: extra, revision: directory.revision,
                               action: .edit(name: "Studio", character: nil))
    }

    private func tick(_ seconds: Double = 2) async {
        world.clock.advance(seconds: seconds)
        await host.tick()
        world.tickAssistants()
    }

    func testLegacyLabelsAndUnsolicitedStateNeverEnableCommandsOrCausePolling() async throws {
        world.act { _, peer, _ in
            peer.stateSections["assistants"] = .object([.init("lines", .array([.string("computer_v1"), .string("picker_v2")]))])
        }
        try await pair(legacy: true)
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", self.directory.json)])
            try peer.sendState(id: "ad.unsolicited", to: device.key, now: now)
            try peer.post("Still here", now: now)
        }
        await until("legacy chat") { self.phone.recorder.rows.contains { $0.text == "Still here" } }
        for _ in 0..<4 { await tick() }
        XCTAssertNil(report.directory)
        XCTAssertNil(report.picker)
        let accepted = try await perform(.submit(rename()))
        XCTAssertFalse(accepted)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(reads.count, 2)
        _ = try await host.say("Hello")
        await until("ordinary send") { self.world.texts == ["Hello"] }
    }

    func testStateChangeFencesLateRepliesAndEqualRevisionRosterReplacement() async throws {
        try await pair()
        let old = try XCTUnwrap(report.access)
        let previous = try XCTUnwrap(reads.first(where: AssistantDiscovery.wantsDirectory)?.requestID)
        let device = try XCTUnwrap(world.device)
        let changed = try ComputerDirectory(computer: directory.computer, revision: directory.revision, name: "Desktop",
                                            reason: nil, entries: [directory.entries[0]])
        try world.act { _, peer, now in
            for _ in 0..<3 { try peer.stateChanged(now: now) }
            try peer.sendState(id: previous, to: device.key, now: now)
            peer.stateSections["assistants"] = .object([.init("computer", changed.json)])
            try peer.post("Barrier", now: now)
        }
        await until("change") { self.phone.recorder.rows.contains { $0.text == "Barrier" } && self.report.access != old }
        XCTAssertNil(report.directory)
        XCTAssertEqual(reads.count, 2)
        let sent = try await perform(.submit(rename()), access: old)
        XCTAssertFalse(sent)
        await tick()
        await until("one new round") { !self.report.refreshing }
        XCTAssertEqual(reads.count, 4)
        XCTAssertNil(report.directory)
        XCTAssertNotNil(report.picker)
        XCTAssertTrue(commands.isEmpty)
    }

    func testANewComputerNameArrivesWithoutANewRevisionAndKeepsCommandsWorking() async throws {
        try await pair()
        let old = try XCTUnwrap(report.access)
        let renamed = try ComputerDirectory(computer: directory.computer, revision: directory.revision, name: "Studio",
                                            reason: nil, entries: directory.entries)
        try world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", renamed.json)])
            try peer.stateChanged(now: now)
        }
        await until("change") { self.report.access != old }
        await tick()
        await until("new name") { !self.report.refreshing && self.report.directory != nil }
        XCTAssertEqual(report.directory, renamed)
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(rename()))
        XCTAssertTrue(sent)
        await until("command") { self.commands.count == 1 }
    }

    /// Asked again so often without an answer.
    private func askAgain(_ times: Int) async throws {
        world.act { _, peer, _ in peer.answerRequests = false }
        for _ in 0..<times {
            let access = report.access, count = reads.count
            try world.act { _, peer, now in try peer.stateChanged(now: now) }
            await until("change") { self.report.access != access }
            await tick()
            await until("both questions") { self.reads.count == count + 2 }
        }
    }

    @MainActor
    private func paired(_ hop: ManualHop) async throws -> ChatFront {
        let front = ChatFront(hop: { work in hop.add(work) }) { sink in
            phone.recorder.forward(to: sink)
            return host
        }
        try await pair()
        hop.run()
        return front
    }

    private func list(revision: Int64, name: String, state: ComputerDirectory.State) throws -> ComputerDirectory {
        try ComputerDirectory(computer: directory.computer, revision: revision, name: directory.name, reason: nil, entries: [
            directory.entries[0], .init(identity: extra, character: .ginger, name: name, state: state)
        ])
    }

    /// The screen keeps its list and its AI choices however often they are
    /// asked for. What is tapped meanwhile waits for the answer.
    @MainActor
    func testATapWhileTheListIsAskedForAgainGoesOutOnceAfterTheAnswer() async throws {
        let hop = ManualHop()
        let front = try await paired(hop)
        let access = try XCTUnwrap(front.remote?.operations.access)
        try await askAgain(3)
        hop.run()
        let asking = try XCTUnwrap(front.remote?.operations)
        XCTAssertNotEqual(asking.access, access)
        XCTAssertNil(asking.directory)
        XCTAssertNil(asking.picker)
        XCTAssertEqual(asking.displayed.access, access)
        XCTAssertEqual(asking.displayed.directory, directory)
        XCTAssertEqual(asking.displayed.picker, picker)
        XCTAssertFalse(asking.displayed.refreshing)

        let operation = try rename()
        let tap = Task { await front.assistantIntent(.submit(operation), using: access) }
        await never("sent on the list from before") { hop.run(); return !self.commands.isEmpty }
        // Only what Work is doing just now differs.
        let answer = try list(revision: directory.revision, name: "Work", state: .working)
        world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", answer.json)])
            peer.answerHeldRequests(now: now)
        }
        await until("sent") { hop.run(); return self.commands.count == 1 }
        let sent = await tap.value
        XCTAssertTrue(sent)
        XCTAssertTrue(commands.first?.value("operation") == operation.json)
        XCTAssertEqual(front.remote?.operations.displayed.access, access)
        XCTAssertEqual(front.remote?.operations.displayed.directory, answer)
        await never("sent twice") { hop.run(); return self.commands.count > 1 }
    }

    @MainActor
    func testATapWhileTheListIsAskedForAgainIsNotSentOnAnotherList() async throws {
        let hop = ManualHop()
        let front = try await paired(hop)
        let access = try XCTUnwrap(front.remote?.operations.access)
        try await askAgain(1)
        hop.run()
        let operation = try rename()
        let tap = Task { await front.assistantIntent(.submit(operation), using: access) }
        await never("sent on the list from before") { hop.run(); return !self.commands.isEmpty }
        let answer = try list(revision: directory.revision + 1, name: "Notes", state: .free)
        world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", answer.json)])
            peer.answerHeldRequests(now: now)
        }
        await until("the other list") {
            hop.run()
            return front.remote?.operations.displayed.directory == answer && front.remote?.operations.refreshing == false
        }
        let sent = await tap.value
        XCTAssertFalse(sent)
        XCTAssertNotEqual(front.remote?.operations.displayed.access, access)
        XCTAssertEqual(front.remote?.operations.neverTook(operation, on: access), true)
        await never("sent after all") { hop.run(); return !self.commands.isEmpty }
    }

    @MainActor
    func testALostConnectionARemovalAndANewScanClearTheScreenAtOnce() async throws {
        let hop = ManualHop()
        let front = try await paired(hop)
        func shown() -> AssistantDesk.Report? { front.remote?.operations.displayed }
        let access = try XCTUnwrap(shown()?.access)
        try await askAgain(1)
        hop.run()
        XCTAssertEqual(shown()?.directory, directory)
        let operation = try rename()
        let tap = Task { await front.assistantIntent(.submit(operation), using: access) }
        await never("sent on the list from before") { hop.run(); return !self.commands.isEmpty }
        world.setOffline(true)
        world.dropConnections()
        await until("nothing shown without a connection") { hop.run(); return shown()?.access == nil }
        XCTAssertNil(shown()?.directory)
        XCTAssertNil(shown()?.picker)
        let sent = await tap.value
        XCTAssertFalse(sent)
        world.setOffline(false)
        await tick(6)
        await until("connected again") { hop.run(); return shown()?.access != nil }
        XCTAssertNil(shown()?.directory)
        world.act { _, peer, now in
            peer.answerRequests = true
            peer.answerHeldRequests(now: now)
        }
        await until("the list is back") { hop.run(); return shown()?.directory == self.directory && shown()?.refreshing == false }
        XCTAssertNotEqual(shown()?.access, access)

        try await askAgain(1)
        hop.run()
        XCTAssertEqual(shown()?.directory, directory)
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in try peer.unpair(device.key, now: now) }
        await until("removed") { hop.run(); return self.phone.recorder.snapshot.phase == .unpaired && shown()?.access == nil }
        XCTAssertNil(shown()?.directory)
        XCTAssertNil(shown()?.picker)
        try await host.pair(payload: world.offer())
        await until("scanned again") { hop.run(); return shown()?.access != nil }
        XCTAssertNil(shown()?.directory)
        XCTAssertNil(shown()?.picker)
        XCTAssertTrue(commands.isEmpty)
    }

    func testWithoutAnAnswerInTheUsualTimeOnlyTheNamesStay() async throws {
        try await pair()
        let access = try XCTUnwrap(report.access)
        try await askAgain(1)
        for _ in 0..<7 { await tick(6) }
        XCTAssertEqual(report.displayed.directory, directory)
        XCTAssertEqual(report.displayed.picker, picker)
        await tick(6)
        await until("given up") { !self.report.unanswered }
        XCTAssertNil(report.displayed.directory)
        XCTAssertNil(report.displayed.picker)
        let known = try XCTUnwrap(report.known)
        XCTAssertTrue(known.sameList(as: directory))
        XCTAssertTrue(known.entries.allSatisfy { $0.state == .unknown })
        let sent = try await perform(.submit(rename()), access: access)
        XCTAssertFalse(sent)
        XCTAssertTrue(commands.isEmpty)
    }

    /// The list is there again, the AI choices are not: a new name goes by
    /// the list alone.
    func testANewNameDoesNotWaitForTheAIChoices() async throws {
        try await pair()
        let shown = try XCTUnwrap(report.displayed.access)
        try await askAgain(1)
        let early = try await perform(.submit(rename()), access: shown)
        XCTAssertFalse(early, "sent on the list from before")
        let question = try XCTUnwrap(reads.last(where: AssistantDiscovery.wantsDirectory)?.requestID)
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in try peer.sendState(id: question, to: device.key, now: now) }
        await until("the list alone") { self.report.directory == self.directory }
        XCTAssertNil(report.picker)
        XCTAssertEqual(report.displayed.picker, picker)
        let sent = try await perform(.submit(rename()), access: shown)
        XCTAssertTrue(sent)
        await until("sent") { self.commands.count == 1 }
    }

    func testProposedHostsRequireThisBasisAndReceiptUsesLiveEpoch() async throws {
        try await pair()
        let model = try PickerModel(id: "vendor/new", label: "New", efforts: [.xhigh], defaultEffort: .xhigh, host: .automatic)
        let query = try PickerHostQuery(context: picker.context, model: model.id)
        let listing = try PickerHosts(query: query, model: model, rows: [.init(slug: "company", name: "Company", degraded: false)])
        world.act { _, peer, _ in peer.stateSections["hosts"] = .object([.init("proposed", listing.json)]) }
        let choice = try PickerSelection(provider: "openrouter", model: model.id, effort: .xhigh, host: .company("company"))
        func pick(_ target: AssistantIdentity, basis: String) throws -> AssistantOperation {
            try AssistantOperation(operationID: "choose", computer: directory.computer, target: target, revision: nil,
                                   action: .pick(.init(basis: basis, selection: choice)))
        }
        let operation = try pick(main, basis: picker.context.basis)
        let premature = try await perform(.submit(operation))
        XCTAssertFalse(premature)
        let asked = try await perform(.hosts(query))
        XCTAssertTrue(asked)
        await until("matching proposed listing") { self.report.hosts == listing }
        let wrong = try await perform(.submit(pick(extra, basis: picker.context.basis)))
        let stale = try await perform(.submit(pick(main, basis: String(repeating: "b", count: 64))))
        XCTAssertFalse(wrong)
        XCTAssertFalse(stale)
        world.act { _, peer, _ in peer.answerRequests = false }
        let accepted = try await perform(.submit(operation))
        XCTAssertTrue(accepted)
        await until("pick") { self.commands.count == 1 }
        let request = try XCTUnwrap(commands.first)
        let device = try XCTUnwrap(world.device)
        XCTAssertEqual(request.number("pairing"), device.pairingGeneration)
        let wrongEpoch = try operation.request(id: XCTUnwrap(request.requestID), pairing: device.pairingGeneration + 1)
        let failure = try AssistantOperationResult(for: operation, code: .stale)
        try world.act { _, peer, now in
            try peer.deliverOperationControl(failure.reply(to: wrongEpoch), to: device.key, now: now)
        }
        await until("foreign receipt consumed") { self.phone.recorder.snapshot.storedThrough == 1 }
        XCTAssertNil(report.receipt)
        XCTAssertTrue(report.pending == operation)
        try world.act { _, peer, now in
            try peer.finishHeldOperation(request, result: failure, now: now)
            try peer.deliverOperationControl(failure.reply(to: request), to: device.key, now: now)
            try peer.post("After receipts", now: now)
        }
        await until("all positions") { self.phone.recorder.snapshot.storedThrough == 4 }
        XCTAssertTrue(report.receipt == failure)
        XCTAssertNil(report.pending)
        XCTAssertNil(report.hosts)
        XCTAssertEqual(phone.recorder.rows.map(\.text), ["After receipts"])
        XCTAssertTrue(phone.recorder.snapshot.remote.records.isEmpty)
        XCTAssertFalse(String(reflecting: report).contains("choose"))
    }

    /// Through the connection: a lost answer, and a change on the computer before the next one.
    func testTheHostsAreAskedForAgainByItself() async throws {
        try await pair()
        let model = try PickerModel(id: "vendor/new", label: "New", efforts: [.xhigh], defaultEffort: .xhigh, host: .automatic)
        let query = try PickerHostQuery(context: picker.context, model: model.id)
        let listing = try PickerHosts(query: query, model: model, rows: [.init(slug: "company", name: "Company", degraded: false)])
        world.act { _, peer, _ in
            peer.stateSections["hosts"] = .object([.init("proposed", listing.json)])
            peer.answerRequests = false
        }
        func lookups() -> [ControlMessage] { world.act { _, peer, _ in peer.requests.filter { $0.has("host_query") } } }
        let asked = try await perform(.hosts(query))
        XCTAssertTrue(asked)
        await until("asked") { lookups().count == 1 }
        let access = report.displayed.access
        await tick(6)
        await until("asked again") { lookups().count == 2 }
        XCTAssertEqual(report.displayed.lookingUp, query)

        try world.act { _, peer, now in try peer.stateChanged(now: now) }
        await until("change") { self.report.displayed.access == access && self.report.access != access }
        world.act { _, peer, now in peer.answerHeldRequests(now: now, where: { $0.has("host_query") }) }
        await tick()
        await until("both questions") { self.reads.filter { !$0.has("host_query") }.count == 4 }
        XCTAssertNil(report.displayed.hosts, "an answer from before the change was taken")
        XCTAssertEqual(report.displayed.lookingUp, query)
        world.act { _, peer, now in peer.answerHeldRequests(now: now) }
        await until("the same choices") { self.report.picker == self.picker }
        await tick()
        await until("asked after the change") { lookups().count == 3 }
        world.act { _, peer, now in peer.answerHeldRequests(now: now) }
        await until("the hosts") { self.report.displayed.hosts == listing }
        XCTAssertEqual(report.displayed.access, access)
        for _ in 0..<10 { await tick(6) }
        XCTAssertEqual(lookups().count, 3)
        XCTAssertTrue(commands.isEmpty)
    }

    func testDeleteRequiresCurrentRevisionIdentityAndExactConfirmation() async throws {
        try await pair()
        let replacement = try AssistantIdentity(id: extra.id, generation: "reused", key: extra.key)
        func deletion(_ target: AssistantIdentity, revision: Int64, name: String) throws -> AssistantOperation {
            try AssistantOperation(operationID: "remove", computer: directory.computer, target: target, revision: revision,
                                   action: .delete(confirmedName: name))
        }
        let invalid = try [
            deletion(extra, revision: 2, name: "Work"),
            deletion(replacement, revision: 3, name: "Work"),
            deletion(extra, revision: 3, name: "work")
        ]
        for request in invalid {
            let admitted = try await perform(.submit(request))
            XCTAssertFalse(admitted)
        }
        XCTAssertTrue(commands.isEmpty)
        let operation = try deletion(extra, revision: 3, name: "Work")
        world.act { _, peer, _ in peer.answerRequests = false }
        let admitted = try await perform(.submit(operation))
        XCTAssertTrue(admitted)
        await until("named deletion") { self.commands.count == 1 }
        let receipt = try AssistantOperationResult(for: operation, code: .stopFailed)
        let request = try XCTUnwrap(commands.first)
        try world.act { _, peer, now in try peer.finishHeldOperation(request, result: receipt, now: now) }
        await until("stop failure") { self.report.receipt == receipt }
        XCTAssertTrue(phone.recorder.rows.isEmpty)
        XCTAssertNil(report.pending)
    }

    func testLostReceiptRestartRetryAndLateFirstAnswer() async throws {
        try await pair()
        let operation = try rename()
        let old = try XCTUnwrap(report.access)
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(operation))
        XCTAssertTrue(sent)
        await until("first attempt") { self.commands.count == 1 }
        let first = try XCTUnwrap(commands.first)
        let duplicate = try await perform(.submit(rename(id: "second")))
        let whileHeld = try await perform(.retry(operationID: "rename"))
        XCTAssertFalse(duplicate)
        XCTAssertFalse(whileHeld)
        let applied = try AssistantOperationResult(for: operation, code: .applied, revision: 4)
        try world.act { _, peer, now in
            try peer.finishHeldOperation(first, result: applied, omitReply: true, now: now)
            peer.answerRequests = true
        }
        await until("transport ack only") { self.report.retryable }
        XCTAssertNil(report.receipt)
        await host.stop()
        host = makeHost(phone)
        await host.start()
        await until("recovered after restart") { self.report.access != old && self.report.retryable }
        XCTAssertTrue(report.pending == operation)
        let obsolete = try await perform(.retry(operationID: "rename"), access: old)
        XCTAssertFalse(obsolete)
        world.act { _, peer, _ in peer.answerRequests = false }
        let retried = try await perform(.retry(operationID: "rename"))
        XCTAssertTrue(retried)
        await until("second attempt") { self.commands.count == 2 }
        let second = try XCTUnwrap(commands.last)
        XCTAssertNotEqual(first.requestID, second.requestID)
        XCTAssertTrue(first.value("operation") == second.value("operation"))
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in
            try peer.deliverOperationControl(applied.reply(to: first), to: device.key, now: now)
            try peer.finishHeldOperation(second, result: applied, now: now)
            peer.answerRequests = true
        }
        await until("both replies consumed") { self.phone.recorder.snapshot.storedThrough == 2 }
        XCTAssertTrue(report.receipt == applied)
        XCTAssertNil(report.pending)
        XCTAssertTrue(phone.recorder.rows.isEmpty)
        await host.stop()
        let asked = reads.count
        host = makeHost(phone)
        await host.start()
        await until("durable settlement") { self.report.receipt == applied && self.report.access != nil && self.report.picker != nil }
        await until("both answers after the restart") { !self.report.refreshing }
        let end = phone.recorder.snapshot, now = end.remote.operations
        let questions = reads.count - asked
        XCTAssertTrue(questions == 2 && !now.refreshing && now.picker != nil, """
            questions \(questions), sessions \(end.sessions), relays \(end.relaysUp), refreshing \(now.refreshing), \
            access \(now.access != nil), picker \(now.picker != nil), directory \(now.directory != nil)
            """)
        XCTAssertNil(report.directory, "a revision older than the committed result was accepted")
        XCTAssertTrue(phone.recorder.rows.isEmpty)
    }

    /// The computer has an outcome for the change, but never gets to say it.
    /// Its list is another one now, and the phone reads it.
    private func loseAnswer(to request: ControlMessage, _ result: AssistantOperationResult,
                            list: ComputerDirectory) async throws {
        let count = reads.count, access = report.access
        try world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", list.json)])
            try peer.finishHeldOperation(request, result: result, omitReply: true, now: now)
            try peer.stateChanged(now: now)
        }
        await until("news") { self.report.access != access }
        await tick()
        await until("both questions") { self.reads.count == count + 2 }
        world.act { _, peer, now in peer.answerHeldRequests(now: now) }
        await until("the newer list") { self.report.directory == list && !self.report.refreshing }
    }

    /// A deleted assistant has no page any more where "Try again" could be
    /// pressed, and until the answer is there nothing else can be changed.
    func testALostAnswerIsAskedForAgainByItselfOncePerConnectionWhenTheListIsNewer() async throws {
        try await pair()
        let operation = try AssistantOperation(operationID: "delete", computer: directory.computer, target: extra,
                                               revision: 3, action: .delete(confirmedName: "Work"))
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(operation))
        XCTAssertTrue(sent)
        await until("deletion") { self.commands.count == 1 }
        let applied = try AssistantOperationResult(for: operation, code: .applied, revision: 4)
        let gone = try ComputerDirectory(computer: directory.computer, revision: 4, name: directory.name, reason: nil,
                                         entries: [directory.entries[0]])
        let first = try XCTUnwrap(commands.first)
        try await loseAnswer(to: first, applied, list: gone)
        await until("asked again by itself") { self.commands.count == 2 }
        let second = try XCTUnwrap(commands.last)
        XCTAssertNotEqual(first.requestID, second.requestID)
        XCTAssertTrue(first.value("operation") == second.value("operation"))
        XCTAssertTrue(report.pending == operation)

        // Lost again: the next time only on another connection.
        try await loseAnswer(to: second, applied, list: gone)
        await tick()
        await never("a third time on the same connection") { self.commands.count > 2 }
        XCTAssertTrue(report.pending == operation)
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { self.report.access == nil }
        world.act { _, peer, _ in peer.answerRequests = true }
        world.setOffline(false)
        await tick(6)
        await until("once more on the new connection") { self.commands.count == 3 }
        XCTAssertTrue(first.value("operation") == commands.last?.value("operation"))
        let device = try XCTUnwrap(world.device)
        let third = try XCTUnwrap(commands.last)
        try world.act { _, peer, now in try peer.deliverOperationControl(applied.reply(to: third), to: device.key, now: now) }
        await until("settled") { self.report.receipt == applied }
        XCTAssertNil(report.pending)
    }

    /// The list is enough: an answer without the AI choices holds nothing up.
    func testALostAnswerIsAskedForAgainWhileTheAIChoicesAreMissing() async throws {
        try await pair()
        let operation = try rename()
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(operation))
        XCTAssertTrue(sent)
        await until("rename") { self.commands.count == 1 }
        world.act { _, peer, _ in peer.stateSections["providers"] = .object([]) }
        try await loseAnswer(to: XCTUnwrap(commands.first), AssistantOperationResult(for: operation, code: .applied, revision: 4),
                             list: list(revision: 4, name: "Studio", state: .free))
        XCTAssertNil(report.picker)
        XCTAssertTrue(report.unanswered)
        await until("asked again by itself") { self.commands.count == 2 }
    }

    /// The computer never made the change and refuses it now for the old
    /// number of its list: other changes are possible again.
    func testARefusalForTheOldListEndsAnUnconfirmedChange() async throws {
        try await pair()
        let operation = try rename()
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(operation))
        XCTAssertTrue(sent)
        await until("rename") { self.commands.count == 1 }
        let newer = try list(revision: 4, name: "Notes", state: .free)
        try await loseAnswer(to: XCTUnwrap(commands.first), AssistantOperationResult(for: operation, code: .unavailable), list: newer)
        await until("asked again by itself") { self.commands.count == 2 }
        let refusal = try AssistantOperationResult(for: operation, code: .stale)
        let request = try XCTUnwrap(commands.last)
        try world.act { _, peer, now in
            try peer.finishHeldOperation(request, result: refusal, now: now)
            peer.answerRequests = true
        }
        await until("refused") { self.report.receipt == refusal }
        XCTAssertNil(report.pending)
        await tick()
        await until("the list again") { self.report.directory == newer && !self.report.refreshing && !self.report.unanswered }
        let next = try AssistantOperation(operationID: "next", computer: directory.computer, target: extra, revision: 4,
                                          action: .edit(name: "Studio", character: nil))
        let accepted = try await perform(.submit(next))
        XCTAssertTrue(accepted)
        await until("the next change") { self.commands.count == 3 }
        XCTAssertTrue(commands.last?.value("operation") == next.json)
    }

    /// The computer took `operation` and was restarted in the middle of it.
    private func lose(_ operation: AssistantOperation, refused code: String? = nil,
                      list: ComputerDirectory? = nil) async throws -> ControlMessage {
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(operation))
        XCTAssertTrue(sent)
        await until("the change") { self.commands.count == 1 }
        let request = try XCTUnwrap(commands.first)
        let asked = reads.count, news = list ?? directory!
        try world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", news.json)])
            try peer.loseHeldOperation(request, refused: code, now: now)
            peer.answerRequests = true
        }
        await until("nothing waits for it any more") { self.report.unsure == operation && self.report.pending == nil }
        XCTAssertNil(report.receipt)
        XCTAssertFalse(report.retryable)
        await tick()
        await until("the list and the AI choices again") {
            self.reads.count == asked + 2 && !self.report.refreshing && self.report.directory == news && self.report.picker != nil
        }
        return request
    }

    /// It can't say what became of the change. No result is coming as a
    /// rule. One that comes all the same counts, even after a restart.
    func testAnUncertainAnswerHoldsNothingUpAndALateResultStillCounts() async throws {
        try await pair()
        let operation = try rename()
        let request = try await lose(operation)
        let repeated = try await perform(.retry(operationID: "rename"))
        XCTAssertFalse(repeated)
        await host.stop()
        host = makeHost(phone)
        await host.start()
        await until("after a restart") { self.report.unsure == operation && self.report.directory == self.directory }
        XCTAssertNil(report.pending)
        let applied = try AssistantOperationResult(for: operation, code: .applied, revision: 4)
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in try peer.deliverOperationControl(applied.reply(to: request), to: device.key, now: now) }
        await until("the late result") { self.report.receipt == applied }
        XCTAssertNil(report.unsure)
        XCTAssertNil(report.pending)
        XCTAssertEqual(commands.count, 1)
        XCTAssertTrue(phone.recorder.rows.isEmpty)
    }

    func testAfterAnUncertainAnswerOnlyAnotherChangeGoesOut() async throws {
        try await pair()
        let operation = try rename()
        let first = try await lose(operation, list: list(revision: 4, name: "Studio", state: .free))
        await tick()
        await never("the same change again") { self.commands.count > 1 }
        let next = try AssistantOperation(operationID: "next", computer: directory.computer, target: extra, revision: 4,
                                          action: .edit(name: "Notes", character: nil))
        world.act { _, peer, _ in peer.answerRequests = false }
        let accepted = try await perform(.submit(next))
        XCTAssertTrue(accepted)
        await until("the next change") { self.commands.count == 2 }
        XCTAssertTrue(report.pending == next)
        XCTAssertNil(report.unsure)
        let late = try AssistantOperationResult(for: operation, code: .applied, revision: 4)
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in
            try peer.deliverOperationControl(late.reply(to: first), to: device.key, now: now)
            try peer.post("After", now: now)
        }
        await until("the late result passed") { self.phone.recorder.rows.last?.text == "After" }
        XCTAssertTrue(report.pending == next, "the result of another change was taken")
        XCTAssertNil(report.receipt)
        let done = try AssistantOperationResult(for: next, code: .applied, revision: 5)
        let second = try XCTUnwrap(commands.last)
        try world.act { _, peer, now in try peer.finishHeldOperation(second, result: done, now: now) }
        await until("its own result") { self.report.receipt == done }
        XCTAssertNil(report.pending)
    }

    /// The computer didn't accept the request at all and sends no result.
    func testAChangeRefusedWithoutAResultHoldsNothingUp() async throws {
        try await pair()
        _ = try await lose(rename(), refused: "invalid")
        await tick()
        await never("the same change again") { self.commands.count > 1 }
        let next = try AssistantOperation(operationID: "next", computer: directory.computer, target: extra, revision: 3,
                                          action: .edit(name: "Notes", character: nil))
        let accepted = try await perform(.submit(next))
        XCTAssertTrue(accepted)
        await until("the next change") { self.commands.count == 2 }
        XCTAssertTrue(commands.last?.value("operation") == next.json)
    }

    func testAfterAnUncertainAIChoiceAnotherOneCanBeMade() async throws {
        try await pair()
        let choice = try PickerSelection(provider: "openrouter", model: "vendor/current", effort: .high, host: .automatic)
        func pick(_ id: String) throws -> AssistantOperation {
            try AssistantOperation(operationID: id, computer: directory.computer, target: main, revision: nil,
                                   action: .pick(.init(basis: picker.context.basis, selection: choice)))
        }
        let screen = report.displayed.access
        _ = try await lose(pick("first"))
        XCTAssertTrue(report.picker == picker)
        XCTAssertNotEqual(report.displayed.access, screen, "the first choice still stands in the way")
        world.act { _, peer, _ in peer.answerRequests = false }
        let accepted = try await perform(.submit(pick("second")))
        XCTAssertTrue(accepted)
        await until("the second choice") { self.commands.count == 2 }
    }

    /// The computer says that this phone was removed, and yet it answers it
    /// again: nothing stays closed. Until then, also after a restart, it does.
    func testARefusedPhoneThatGetsTheListAgainMayChangeItAgain() async throws {
        try await pair()
        let operation = try rename()
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = try await perform(.submit(operation))
        XCTAssertTrue(sent)
        await until("rename") { self.commands.count == 1 }
        let refusal = try AssistantOperationResult(for: operation, code: .revoked)
        let request = try XCTUnwrap(commands.first)
        try world.act { _, peer, now in try peer.finishHeldOperation(request, result: refusal, now: now) }
        await until("refused") { self.report.receipt == refusal }
        XCTAssertTrue(report.revoked)
        world.act { _, peer, _ in peer.answerRequests = true }
        let asked = await host.assistantIntent(.refresh, using: try XCTUnwrap(report.access), ticket: PairingTicket())
        XCTAssertEqual(asked, .admitted)
        await tick()
        await until("the list again") { self.report.directory == self.directory && !self.report.refreshing }
        XCTAssertEqual(report.receipt, refusal)
        XCTAssertFalse(report.revoked)

        var restarted = AssistantDesk()
        var saved = AssistantJournal(owner: try XCTUnwrap(report.access).owner)
        saved.receipt = refusal
        restarted.restore(saved)
        XCTAssertTrue(restarted.report.revoked)
    }

    func testGapBeforeReceiptSurvivesReconnectAndUnpairRevokesReading() async throws {
        try await pair()
        let access = try XCTUnwrap(report.access)
        let operation = try AssistantOperation(operationID: "add", computer: directory.computer, target: main, revision: 3,
                                              action: .create(name: "New", character: .tofu, choice: nil))
        world.act { _, peer, _ in peer.answerRequests = false }
        let admitted = try await perform(.submit(operation))
        XCTAssertTrue(admitted)
        await until("request") { self.commands.count == 1 }
        let request = try XCTUnwrap(commands.first)
        let identity = try AssistantIdentity(id: "new", generation: "three", key: nil)
        let result = try AssistantOperationResult(for: operation, code: .applied, resolved: identity, revision: 4)
        try world.act { _, peer, now in
            try peer.loseFirstDelivery("Before", now: now)
            try peer.finishHeldOperation(request, result: result, now: now)
            try peer.post("After", now: now)
            peer.answerRequests = true
        }
        await until("transport ack") { self.report.retryable }
        XCTAssertEqual(phone.recorder.snapshot.storedThrough, 0)
        XCTAssertTrue(phone.recorder.rows.isEmpty)
        XCTAssertNil(report.receipt)
        world.setOffline(true)
        world.dropConnections()
        await until("no authority offline") { self.report.access == nil }
        XCTAssertTrue(report.pending == operation)
        world.setOffline(false)
        await tick(6)
        await until("gap closed by normal retransmission") { self.phone.recorder.snapshot.storedThrough == 3 }
        XCTAssertTrue(report.receipt == result)
        XCTAssertEqual(phone.recorder.rows.map(\.text), ["Before", "After"])
        XCTAssertNotEqual(report.access, access)
        XCTAssertEqual(commands.count, 1)
        let device = try XCTUnwrap(world.device)
        try world.act { _, peer, now in try peer.unpair(device.key, now: now) }
        await until("unpaired") { self.phone.recorder.snapshot.phase == .unpaired }
        XCTAssertNil(report.access)
        XCTAssertNil(report.receipt)
        let ignored = try await perform(.submit(operation), access: access)
        XCTAssertFalse(ignored)
    }

    func testWriteFailureBeforeEnqueueIsRecoverableAndCancelledIntentDoesNothing() async throws {
        try await pair()
        let ticket = PairingTicket()
        ticket.revoke()
        let access = try XCTUnwrap(report.access)
        let operation = try rename()
        let cancelled = await host.assistantIntent(.submit(operation), using: access, ticket: ticket)
        XCTAssertEqual(cancelled, .refused)
        XCTAssertNil(report.pending)
        phone.disk.failNextSaves(1)
        let admitted = try await perform(.submit(operation))
        XCTAssertTrue(admitted)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertTrue(report.pending == operation)
        world.act { _, peer, _ in peer.answerRequests = false }
        await until("retry offered") { self.report.retryable }
        let retry = try await perform(.retry(operationID: operation.operationID))
        XCTAssertTrue(retry)
        await until("same body") { self.commands.count == 1 }
        XCTAssertTrue(commands.first?.value("operation") == operation.json)
    }

    func testExtraOnlyPickerWorksIndependentlyAndCannotUseMainDirectory() async throws {
        let local = try snapshot(for: extra)
        let offer = try world.act(on: other) { peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", self.directory.json)])
            peer.stateSections["providers"] = .object([.init("picker", local.json)])
            return try peer.offer(now: now)
        }
        await host.start()
        try await host.pair(payload: offer)
        await until("extra picker") { self.report.picker == local && !self.report.refreshing }
        XCTAssertNil(report.directory)
        let wrong = try await perform(.submit(rename()))
        XCTAssertFalse(wrong)
        _ = try await host.say("Independent")
        await until("chat on extra only") { self.world.act(on: self.other) { peer, _ in peer.texts == ["Independent"] } }
        XCTAssertTrue(world.texts.isEmpty)
        let choice = try PickerSelection(provider: "openrouter", model: "vendor/current", effort: .high, host: .automatic)
        let operation = try AssistantOperation(operationID: "defer", computer: directory.computer, target: extra, revision: nil,
                                              action: .pick(.init(basis: local.context.basis, selection: choice)))
        world.act(on: other) { peer, _ in peer.answerRequests = false }
        let accepted = try await perform(.submit(operation))
        XCTAssertTrue(accepted)
        await until("only extra received pick") {
            self.world.act(on: self.other) { peer, _ in peer.requests.contains { $0.has("operation") } }
        }
        XCTAssertTrue(commands.isEmpty)
        let deferred = try AssistantOperationResult(for: operation, code: .pending)
        try world.act(on: other) { peer, now in
            let request = try XCTUnwrap(peer.requests.first { $0.has("operation") })
            try peer.finishHeldOperation(request, result: deferred, now: now)
        }
        await until("deferred receipt") { self.report.receipt == deferred }
        XCTAssertNil(report.pending)
        XCTAssertTrue(report.deferred == operation)
        XCTAssertEqual(phone.recorder.rows.map(\.text), ["Independent"])
        await host.stop()
        host = makeHost(phone)
        world.act(on: other) { peer, _ in peer.answerRequests = true }
        await host.start()
        await until("pending survives restart") { self.report.deferred == operation && self.report.picker == local }
        let settled = try PickerSnapshot(context: local.context, providers: local.providers, active: local.active,
                                        change: .init(operationID: "defer", status: .applied, selection: choice))
        try world.act(on: other) { peer, now in
            peer.stateSections["providers"] = .object([.init("picker", settled.json)])
            try peer.stateChanged(now: now)
        }
        await until("invalidation") { self.report.picker == nil }
        await tick()
        await until("settlement") { self.report.picker == settled && self.report.deferred == nil }
    }

    private func grant(for request: ControlMessage) throws -> (AssistantOperationResult, ControlMessage) {
        let device = try XCTUnwrap(world.device)
        let operation = try AssistantOperation(request: request, assistant: directory.computer, pairing: device.pairingGeneration)
        let result = try AssistantOperationResult(for: operation, code: .applied, revision: 3)
        let association = try LinkAssociation(request: request, result: result, main: device)
        return try world.act { _, peer, now in
            let offer = try self.other.delegatedOffer(association, main: peer, now: now)
            return (result, try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: now))
        }
    }

    func testEarlyGrantUsesReservedKeyOnce() async throws {
        try await exerciseEnrollment(grantFirst: true)
    }

    func testEnrollmentReceiptBeforeGrant() async throws {
        try await exerciseEnrollment(grantFirst: false)
    }

    func testLostGrantCannotBeCompletedAfterRestart() async throws {
        try await pair()
        let child = TestPhone(world: world)
        let destination = makeHost(child, slot: .additional(other.publicKey))
        await destination.start()
        let old = try XCTUnwrap(report.access)
        let device = try XCTUnwrap(world.device)
        world.act { _, peer, _ in peer.answerRequests = false }
        let task = Task { [host = host!, extra = extra!] in
            await host.enrollAssistant(extra, using: old, into: destination, intent: EnrollmentIntent())
        }
        defer { task.cancel() }
        await until("request") { self.commands.count == 1 }
        let request = try XCTUnwrap(commands.first)
        let (result, grant) = try self.grant(for: request)
        try world.act { _, peer, now in
            try peer.finishHeldOperation(request, result: result, now: now)
            peer.answerRequests = true
        }
        await until("receipt without grant") { self.report.enrollmentResult == result }
        await host.stop()
        let handed = await task.value
        XCTAssertFalse(handed)
        host = makeHost(phone)
        await host.start()
        await until("new session") { self.report.access != old && self.report.directory != nil }
        try world.act { _, peer, now in
            try peer.deliverOperationControl(grant, to: device.key, now: now)
            try peer.deliverOperationControl(result.reply(to: request), to: device.key, now: now)
            try peer.post("After restart", now: now)
        }
        await until("late grant passed") { self.phone.recorder.rows.last?.text == "After restart" }
        XCTAssertEqual(commands.count, 1)
        XCTAssertNil(report.pending)
        XCTAssertNil(report.enrollmentResult)
        XCTAssertNil(child.keys.current)
        XCTAssertEqual(phone.recorder.rows.map(\.text), ["After restart"])
        await destination.stop()
    }

    /// The clock stands still until the wait is over: it doesn't take the minute.
    func testAnUncertainAnswerEndsConnectingAtOnceAndTheNextAttemptWorks() async throws {
        try await exerciseConnectingWithoutAResult(refused: nil)
    }

    func testARefusalWithoutAResultEndsConnectingAtOnceAndTheNextAttemptWorks() async throws {
        try await exerciseConnectingWithoutAResult(refused: "invalid")
    }

    private func exerciseConnectingWithoutAResult(refused code: String?) async throws {
        try await pair()
        let child = TestPhone(world: world)
        let destination = makeHost(child, slot: .additional(other.publicKey))
        await destination.start()
        let access = try XCTUnwrap(report.access)
        let device = try XCTUnwrap(world.device)
        let asked = reads.count
        world.act { _, peer, _ in peer.answerRequests = false }
        let task = Task { [host = host!, extra = extra!] in
            await host.enrollAssistant(extra, using: access, into: destination, intent: EnrollmentIntent())
        }
        defer { task.cancel() }
        await until("enrollment") { self.commands.count == 1 && self.report.enrolling == self.extra }
        let request = try XCTUnwrap(commands.first)
        let (result, grant) = try self.grant(for: request)
        try world.act { _, peer, now in
            try peer.loseHeldOperation(request, refused: code, now: now)
            peer.answerRequests = true
        }
        await until("nothing waits for it any more") { self.report.enrolling == nil }
        if report.enrolling != nil { task.cancel() }
        let handed = await task.value
        XCTAssertFalse(handed)
        await tick()
        await until("the list again") { self.reads.count == asked + 2 && self.report.directory == self.directory }
        try world.act { _, peer, now in
            try peer.deliverOperationControl(result.reply(to: request), to: device.key, now: now)
            try peer.deliverOperationControl(grant, to: device.key, now: now)
            try peer.post("After", now: now)
        }
        await until("late answers passed") { self.phone.recorder.rows.last?.text == "After" }
        XCTAssertNil(child.keys.current)
        XCTAssertEqual(commands.count, 1)
        let connected = try await enroll(into: destination)
        XCTAssertTrue(connected)
        await destination.stop()
    }

    private func exerciseEnrollment(grantFirst: Bool) async throws {
        try await pair()
        let child = TestPhone(world: world)
        let destination = makeHost(child, slot: .additional(other.publicKey))
        await destination.start()
        let access = try XCTUnwrap(report.access)
        let device = try XCTUnwrap(world.device)
        world.act { _, peer, _ in peer.answerRequests = false }
        let task = Task { [host = host!, extra = extra!] in
            await host.enrollAssistant(extra, using: access, into: destination, intent: EnrollmentIntent())
        }
        defer { task.cancel() }
        await until("enrollment") { self.commands.count == 1 }
        let request = try XCTUnwrap(commands.first)
        let (result, grant) = try self.grant(for: request)
        let operation = try AssistantOperation(request: request)
        guard case .enroll(let intended) = operation.action else { return XCTFail("wrong action") }
        XCTAssertNil(report.pending)
        XCTAssertNil(child.keys.current)
        if grantFirst {
            try world.act { _, peer, now in
                try peer.deliverOperationControl(grant, to: device.key, now: now)
                try peer.post("Barrier", now: now)
            }
            await until("early grant alone") { self.phone.recorder.snapshot.storedThrough == 1 }
            XCTAssertNil(child.keys.current)
        }
        try world.act { _, peer, now in try peer.finishHeldOperation(request, result: result, now: now) }
        if !grantFirst {
            await until("public result alone") { self.report.enrollmentResult == result }
            XCTAssertNil(child.keys.current)
            try world.act { _, peer, now in try peer.deliverOperationControl(grant, to: device.key, now: now) }
        }
        await until("normal extra reconciliation") { child.recorder.snapshot.reconciled }
        if !child.recorder.snapshot.reconciled { task.cancel() }
        let handed = await task.value
        XCTAssertTrue(handed)
        XCTAssertEqual(child.keys.current?.publicKey, intended)
        XCTAssertNotEqual(intended, device.key)
        try world.act { _, peer, now in
            try peer.deliverOperationControl(grant, to: device.key, now: now)
            try peer.deliverOperationControl(result.reply(to: request), to: device.key, now: now)
            try peer.post("Done", now: now)
        }
        await until("late replay consumed") { self.phone.recorder.rows.last?.text == "Done" }
        XCTAssertEqual(child.keys.saves, 1)
        XCTAssertTrue(phone.recorder.rows.allSatisfy { $0.kind == .text })
        XCTAssertTrue(phone.recorder.problems.isEmpty)
        let journal = try SQLiteChatStore(url: phone.directory.appendingPathComponent("operations.sqlite"))
            .assistantJournal(access.owner)
        XCTAssertNil(journal.pending)
        XCTAssertNil(journal.receipt)
        XCTAssertFalse(try journal.encoded().contains(operation.operationID))
        let payload = try XCTUnwrap(grant.value("grant")?.member("offer")?.stringValue)
        for disk in [phone.disk, child.disk] {
            XCTAssertFalse(String(decoding: disk.bytes(.app) ?? [], as: UTF8.self).contains(payload))
        }
        await destination.stop()
    }

    /// The whole way of a kept chat, with real hosts and stores.
    func testKeptChatOfAnExtraGoesOnAfterItsComputerWasScannedAgain() async throws {
        try await pair()
        let child = TestPhone(world: world)
        let destination = makeHost(child, slot: .additional(other.publicKey))
        await destination.start()
        func chat() -> [String] {
            let store = SQLiteChatStore(url: child.directory.appendingPathComponent("operations.sqlite"))
            guard case .value(let rows) = store.rows(of: other.publicKey.hex) else { return ["unreadable"] }
            return rows.map(\.text)
        }
        let first = try XCTUnwrap(world.device).key.hex
        var handed = try await enroll(into: destination)
        XCTAssertTrue(handed)
        await until("first connection") { child.recorder.snapshot.reconciled }
        await until("whose it is") {
            let said = child.recorder.snapshot.remote.operations
            return said.identity == self.extra && said.computer == self.directory.computer
        }
        try world.act(on: other) { peer, now in try peer.post("Before", now: now) }
        await until("its chat") { chat() == ["Before"] }
        // The computer's own chat keeps that, whatever happens to this one.
        await until("nobody yet") { self.phone.recorder.snapshot.connectedAssistants == [] }
        await host.noteConnected(extra, computer: directory.computer, device: first)
        await until("noted") { self.phone.recorder.snapshot.connectedAssistants == [self.other.publicKey.hex] }

        // Forgotten by itself: the same scan never brings it back.
        var ended = await destination.forget()
        XCTAssertEqual(ended, .ended)
        await until("its end on the computer") { self.world.act(on: self.other) { peer, _ in peer.devices.isEmpty } }
        let asked = commands.count
        handed = await host.enrollAssistant(extra, using: try XCTUnwrap(report.access), into: destination, intent: EnrollmentIntent())
        XCTAssertFalse(handed)
        XCTAssertEqual(commands.count, asked)
        XCTAssertEqual(child.recorder.snapshot.phase, .unpaired)
        XCTAssertEqual(chat(), ["Before"])

        ended = await host.forget()
        XCTAssertEqual(ended, .ended)
        await until("the end of the computer's own") { self.world.device == nil }
        try await host.pair(payload: world.offer())
        await until("nobody since the new scan") { self.phone.recorder.snapshot.connectedAssistants == [] }
        await host.noteConnected(extra, computer: directory.computer, device: first)
        XCTAssertEqual(phone.recorder.snapshot.connectedAssistants, [])
        handed = try await enroll(into: destination)
        let second = try XCTUnwrap(world.device).key.hex
        XCTAssertNotEqual(second, first)
        XCTAssertTrue(handed)
        await until("second connection") { child.recorder.snapshot.reconciled }
        try world.act(on: other) { peer, now in try peer.post("After", now: now) }
        await until("the same chat") { chat() == ["Before", "After"] }
        await destination.stop()
    }

    /// One complete exchange. False: the phone did not take the connection.
    private func enroll(into destination: PhoneHost) async throws -> Bool {
        await until("the computer's list") {
            self.report.access != nil && !self.report.refreshing && self.report.directory == self.directory
        }
        let access = try XCTUnwrap(report.access)
        let device = try XCTUnwrap(world.device)
        let sent = commands.count
        world.act { _, peer, _ in peer.answerRequests = false }
        let task = Task { [host = host!, extra = extra!] in
            await host.enrollAssistant(extra, using: access, into: destination, intent: EnrollmentIntent())
        }
        defer { task.cancel() }
        await until("enrollment") { self.commands.count == sent + 1 }
        let request = try XCTUnwrap(commands.last)
        let (result, grant) = try self.grant(for: request)
        try world.act { _, peer, now in
            try peer.finishHeldOperation(request, result: result, now: now)
            try peer.deliverOperationControl(grant, to: device.key, now: now)
            peer.answerRequests = true
        }
        return await task.value
    }

    func testCancelledOrUnpairedEnrollmentCannotRedeemLateGrant() async throws {
        try await pair()
        let child = TestPhone(world: world)
        let destination = makeHost(child, slot: .additional(other.publicKey))
        await destination.start()
        let access = try XCTUnwrap(report.access)
        let device = try XCTUnwrap(world.device)
        let wrong = await host.enrollAssistant(extra, using: access, into: host, intent: EnrollmentIntent())
        XCTAssertFalse(wrong)
        world.act { _, peer, _ in peer.answerRequests = false }
        for index in 0..<2 {
            let task = Task { [host = host!, extra = extra!] in
                await host.enrollAssistant(extra, using: access, into: destination, intent: EnrollmentIntent())
            }
            defer { task.cancel() }
            await until("fresh enrollment") { self.commands.count == index + 1 }
            let request = try XCTUnwrap(commands.last)
            let (result, grant) = try self.grant(for: request)
            if index == 0 {
                task.cancel()
                let cancelled = await task.value
                XCTAssertFalse(cancelled)
                try world.act { _, peer, now in
                    try peer.finishHeldOperation(request, result: result, now: now)
                    try peer.deliverOperationControl(grant, to: device.key, now: now)
                    try peer.post("Barrier", now: now)
                }
                await until("late answers") { self.phone.recorder.rows.last?.text == "Barrier" }
            } else {
                try world.act { _, peer, now in
                    try peer.deliverOperationControl(grant, to: device.key, now: now)
                    try peer.unpair(device.key, now: now)
                }
                await until("main removed") { self.phone.recorder.snapshot.phase == .unpaired }
                if phone.recorder.snapshot.phase != .unpaired { task.cancel() }
                let removed = await task.value
                XCTAssertFalse(removed)
            }
            XCTAssertNil(child.keys.current)
            XCTAssertTrue(child.recorder.rows.isEmpty)
        }
        await destination.stop()
    }
}

/// The desk of one connected assistant alone, answered by hand second by
/// second.
final class AssistantQuestionTests: XCTestCase {
    private final class Journals: AssistantOperationStore {
        func bindAssistant(_ identity: AssistantIdentity, computer: LinkPublicKey, device: LinkPublicKey) throws {}
        func boundAssistants(device: LinkPublicKey) throws -> Set<String> { [] }
        func assistantJournal(_ owner: AssistantJournal.Owner) throws -> AssistantJournal { AssistantJournal(owner: owner) }
        func saveAssistantJournal(_ value: AssistantJournal) throws {}
    }

    private enum Answer { case none, withoutChoices, complete }

    private var desk = AssistantDesk()
    private var computer: LinkPublicKey!
    private var key: LinkPublicKey!
    private var picker: PickerSnapshot!
    private var questions: [ControlMessage] = []

    override func setUpWithError() throws {
        computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        key = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let work = try AssistantIdentity(id: "work", generation: "two", key: key)
        let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
        let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
        picker = try PickerSnapshot(context: PickerBasis(computer: computer, target: work, basis: String(repeating: "a", count: 64)),
                                    providers: [provider], active: provider.id)
        try connect(as: work)
    }

    /// `identity` nil: no list and no answer ever said which assistant it is.
    private func connect(as identity: AssistantIdentity?) throws {
        var journal = AssistantJournal(owner: .init(scope: ChatScope(assistant: key.hex, device: computer.hex, wipe: 0), pairing: 1))
        if let identity { try journal.bind(computer, identity) }
        desk = AssistantDesk()
        desk.restore(journal)
        desk.refresh()
        questions = []
    }

    private func reply(_ answer: Answer, to question: ControlMessage, at second: Int64) throws {
        guard answer != .none else { return }
        let state = try ControlMessage(.state, [
            .init("id", .string(XCTUnwrap(question.requestID))), .init("v", .integer(1)),
            .init("sections", .object([.init("providers", .object([]))])),
        ])
        let message = answer == .complete ? try AssistantDiscovery.adding(picker, to: state, for: question) : state
        XCTAssertTrue(desk.take(message, from: key, now: second * 1_000, store: Journals()))
    }

    /// The seconds at which the AI choices were asked for. `answer` says
    /// what the computer replies to the first question, the second and so on.
    private func seconds(_ range: ClosedRange<Int64>, _ answer: (Int) -> Answer) throws -> [Int64] {
        var asked: [Int64] = []
        for second in range {
            guard let question = desk.next(.picker, now: second * 1_000, id: "ad.\(second)") else { continue }
            asked.append(second)
            questions.append(question)
            try reply(answer(asked.count), to: question, at: second)
        }
        return asked
    }

    func testAIChoicesMissingOnceAreAskedForAgain() throws {
        XCTAssertEqual(try seconds(0...1) { _ in .withoutChoices }, [0])
        XCTAssertNil(desk.report.picker)
        XCTAssertFalse(desk.report.refreshing, "the rest waits for them")
        XCTAssertEqual(try seconds(2...400) { _ in .complete }, [2])
        XCTAssertEqual(desk.report.picker, picker)
    }

    /// The screen keeps the AI it showed before until this says `answered`.
    func testTheScreenLearnsWhetherTheAIChoicesAreStillToCome() throws {
        XCTAssertEqual(desk.report.choices, .asked)
        XCTAssertEqual(try seconds(0...4) { _ in .none }, [0])
        XCTAssertEqual(desk.report.choices, .asked)
        XCTAssertEqual(try seconds(5...5) { _ in .none }, [5])
        XCTAssertEqual(desk.report.choices, .late)
        // Silence is no answer, however long it lasts.
        XCTAssertEqual(try seconds(6...100) { _ in .none }, [10, 15, 23, 37, 67])
        XCTAssertEqual(desk.report.choices, .late)
        try reply(.complete, to: XCTUnwrap(questions.last), at: 100)
        XCTAssertEqual(desk.report.choices, .answered)

        // Neither is a computer that was busy, also after the next connection.
        desk.refresh()
        XCTAssertEqual(desk.report.choices, .asked)
        XCTAssertEqual(try seconds(101...101) { _ in .withoutChoices }, [101])
        XCTAssertEqual(desk.report.choices, .late)
        desk.close()
        desk.refresh()
        XCTAssertEqual(desk.report.choices, .late)
        XCTAssertEqual(try seconds(103...103) { _ in .complete }, [103])
        XCTAssertEqual(desk.report.choices, .answered)

        // A version without them, and a computer that never sent a list.
        desk.refresh()
        desk.computer(ignoresQuestions: false, hasNoList: true)
        XCTAssertEqual(desk.report.choices, .answered)
        desk.refresh()
        XCTAssertEqual(desk.report.choices, .answered)
        try connect(as: nil)
        XCTAssertEqual(desk.report.choices, .answered)
    }

    func testAIChoicesThatNeverComeAreAskedForEverMoreRarely() throws {
        XCTAssertEqual(try seconds(0...230) { _ in .withoutChoices }, [0, 2, 4, 8, 16, 30, 60, 120])
        XCTAssertFalse(desk.report.refreshing)

        // A version that doesn't know them, and one never seen in a list.
        desk.refresh()
        desk.computer(ignoresQuestions: false, hasNoList: true)
        XCTAssertEqual(try seconds(300...700) { _ in .withoutChoices }, [300])
        try connect(as: nil)
        XCTAssertEqual(try seconds(0...400) { _ in .withoutChoices }, [0])
    }

    /// Its last answer had none. When the computer is asked again, only the
    /// list counts, even while the question for them has to wait a second.
    func testNothingWaitsAgainForMissingAIChoices() throws {
        XCTAssertEqual(try seconds(0...0) { _ in .withoutChoices }, [0])
        desk.refresh()
        XCTAssertFalse(desk.report.refreshing, "the chat waits for them again")
        XCTAssertEqual(try seconds(0...0) { _ in .none }, [])
        XCTAssertFalse(desk.report.refreshing, "the chat waits for them again")
        XCTAssertEqual(try seconds(1...1) { _ in .complete }, [1])
        XCTAssertEqual(desk.report.picker, picker)

        // Once it sends them, its next answer is complete only with them.
        desk.refresh()
        XCTAssertTrue(desk.report.refreshing)
    }

    /// The same AI as the first assistant's needs no choice. One that
    /// somebody chose must still be there.
    func testOnlyAChosenAIWaitsForTheAIChoices() throws {
        let main = try AssistantIdentity(id: "default", generation: "one", key: computer)
        func create(_ choice: AssistantOperation.Choice?) throws -> AssistantDesk.Intent {
            .submit(try AssistantOperation(operationID: "create", computer: computer, target: main, revision: 1,
                                           action: .create(name: "Notes", character: .tofu, choice: choice)))
        }
        let chosen = try PickerSelection(provider: "chatgpt", model: "small", effort: .high)
        var report = desk.report
        report.shown = AssistantDesk.Shown(access: try XCTUnwrap(report.access), loading: false, picker: picker)
        let choice = try AssistantOperation.Choice(basis: picker.context.basis, selection: chosen)
        XCTAssertFalse(report.unanswered(for: try create(nil)))
        XCTAssertTrue(report.unanswered(for: try create(choice)))
    }

    func testALostAnswerIsAskedForAgainAfterFiveSeconds() throws {
        XCTAssertEqual(try seconds(0...4) { _ in .none }, [0])
        XCTAssertTrue(desk.report.refreshing)
        XCTAssertEqual(try seconds(5...44) { _ in .none }, [5, 10, 15, 23, 37])
        XCTAssertFalse(desk.report.refreshing, "the rest still waits for them")

        // The answer to an earlier question counts as well.
        try reply(.complete, to: questions[1], at: 44)
        XCTAssertEqual(desk.report.picker, picker)
        XCTAssertEqual(try seconds(45...400) { _ in .none }, [])
    }

    // The hosts of a model on the AI page.

    /// The choices now also offer OpenRouter, whose hosts are asked for one by one.
    private func lookUp(basis: String = "a", at second: Int64) throws -> (query: PickerHostQuery, listing: PickerHosts) {
        let model = try PickerModel(id: "vendor/small", label: "Small", efforts: [.high], defaultEffort: .high, host: .automatic)
        let provider = try PickerProvider(id: "openrouter", label: "OpenRouter", model: model.id, effort: .high, models: [model])
        picker = try PickerSnapshot(context: PickerBasis(computer: computer, target: picker.context.target, basis: String(repeating: basis, count: 64)),
                                    providers: [provider], active: provider.id)
        desk.refresh()
        XCTAssertEqual(try seconds(second...second) { _ in .complete }, [second])
        let query = try PickerHostQuery(context: picker.context, model: model.id)
        XCTAssertTrue(desk.lookup(query))
        questions = []
        return (query, try PickerHosts(query: query, model: model, rows: [.init(slug: "company", name: "Company", degraded: false)]))
    }

    /// The seconds at which the hosts were asked for. None of these questions is answered.
    private func lookups(_ range: ClosedRange<Int64>) -> [Int64] {
        range.filter { second in
            guard let question = desk.next(.hosts, now: second * 1_000, id: "ad.hosts.\(second)") else { return false }
            questions.append(question)
            return true
        }
    }

    /// `listing` nil: the answer has none. True if the phone had a use for it.
    @discardableResult
    private func answer(_ question: ControlMessage, _ listing: PickerHosts?, at second: Int64) throws -> Bool {
        let state = try ControlMessage(.state, [
            .init("id", .string(XCTUnwrap(question.requestID))), .init("v", .integer(1)),
            .init("sections", .object([.init("hosts", .object([]))])),
        ])
        let message = try listing.map { try AssistantDiscovery.adding($0, to: state, for: question) } ?? state
        return desk.take(message, from: key, now: second * 1_000, store: Journals())
    }

    func testALostAnswerAboutTheHostsIsAskedForAgainAfterFiveSeconds() throws {
        let (query, listing) = try lookUp(at: 0)
        XCTAssertEqual(lookups(0...19), [0, 5, 10, 15])
        XCTAssertEqual(Set(questions.map(\.requestID)).count, 4)
        XCTAssertEqual(desk.report.lookingUp, query)
        // The answer to an earlier question counts as well, once.
        XCTAssertTrue(try answer(questions[1], listing, at: 19))
        XCTAssertEqual(desk.report.hosts, listing)
        XCTAssertNil(desk.report.lookingUp)
        XCTAssertFalse(try answer(questions[2], listing, at: 20))
        XCTAssertEqual(lookups(20...400), [])
    }

    /// Also when the page was closed long ago: it ends by itself. The next page starts from the beginning.
    func testNobodyAsksForTheHostsWithoutEnd() throws {
        let (query, listing) = try lookUp(at: 0)
        XCTAssertEqual(lookups(0...44), [0, 5, 10, 15, 23, 37])
        XCTAssertEqual(desk.report.lookingUp, query)
        XCTAssertEqual(lookups(45...400), [])
        XCTAssertNil(desk.report.lookingUp)
        XCTAssertNil(desk.report.hosts)
        XCTAssertFalse(desk.report.hostsMissing, "nobody answered")
        XCTAssertFalse(try answer(questions[5], listing, at: 400))
        XCTAssertNil(desk.report.hosts)

        XCTAssertTrue(desk.lookup(query))
        XCTAssertEqual(lookups(401...407), [401, 406])
        XCTAssertTrue(try answer(XCTUnwrap(questions.last), listing, at: 407))
        XCTAssertEqual(desk.report.hosts, listing)
    }

    func testTheHostsAreAskedForAtOnceWhenSomethingChangedMeanwhile() throws {
        let (query, listing) = try lookUp(at: 0)
        XCTAssertEqual(lookups(0...1), [0])
        let access = desk.report.displayed.access
        desk.refresh()
        XCTAssertEqual(desk.report.displayed.lookingUp, query, "the page no longer waits for them")
        // The answer from before the change comes too late, and the page doesn't take it for a failure.
        XCTAssertFalse(try answer(questions[0], listing, at: 2))
        XCTAssertEqual(desk.report.displayed.lookingUp, query)
        XCTAssertNil(desk.report.displayed.hosts)
        XCTAssertEqual(try seconds(2...2) { _ in .complete }, [2])
        XCTAssertEqual(lookups(2...6), [2])
        XCTAssertFalse(try answer(questions[0], listing, at: 6))
        XCTAssertTrue(try answer(XCTUnwrap(questions.last), listing, at: 6))
        XCTAssertEqual(desk.report.displayed.hosts, listing)
        XCTAssertEqual(desk.report.displayed.access, access, "the page has to start again")
    }

    /// Other AI choices: the page takes the new ones and asks for their hosts itself.
    func testHostsOfOlderAIChoicesAreNeverTaken() throws {
        let old = try lookUp(at: 0)
        XCTAssertEqual(lookups(0...0), [0])
        let question = questions[0], access = desk.report.displayed.access
        let new = try lookUp(basis: "b", at: 1)
        XCTAssertNotEqual(desk.report.displayed.access, access)
        XCTAssertEqual(desk.report.lookingUp, new.query)
        XCTAssertFalse(try answer(question, old.listing, at: 1))
        XCTAssertNil(desk.report.hosts)
        XCTAssertFalse(desk.lookup(old.query))
        XCTAssertEqual(lookups(1...1), [1])
        XCTAssertTrue(try answer(questions[0], new.listing, at: 1))
        XCTAssertEqual(desk.report.hosts, new.listing)
    }

    /// The computer may answer a later question at once without them, while it still fetches them for an earlier one.
    func testAnAnswerWithoutTheHostsEndsOnlyItsOwnQuestion() throws {
        let (query, listing) = try lookUp(at: 0)
        XCTAssertEqual(lookups(0...5), [0, 5])
        XCTAssertTrue(try answer(questions[1], nil, at: 5))
        XCTAssertEqual(desk.report.lookingUp, query, "the first question is still open")
        XCTAssertFalse(desk.report.hostsMissing)
        XCTAssertTrue(try answer(questions[0], listing, at: 6))
        XCTAssertEqual(desk.report.hosts, listing)
        XCTAssertFalse(desk.report.hostsMissing)

        // Only the page knows whether anybody still wants them, so the desk leaves it at that.
        XCTAssertTrue(desk.lookup(query))
        questions = []
        XCTAssertEqual(lookups(7...7), [7])
        XCTAssertTrue(try answer(questions[0], nil, at: 7))
        XCTAssertNil(desk.report.lookingUp)
        XCTAssertTrue(desk.report.hostsMissing)
        XCTAssertEqual(lookups(8...400), [])
        XCTAssertTrue(desk.lookup(query))
        XCTAssertFalse(desk.report.hostsMissing)
    }

    func testAIChoicesStayOnTheScreenWhileTheComputerIsBusy() throws {
        _ = try seconds(0...0) { _ in .complete }
        let access = try XCTUnwrap(desk.report.access)
        desk.refresh()
        XCTAssertEqual(try seconds(1...2) { _ in .withoutChoices }, [1])
        XCTAssertNil(desk.report.picker)
        XCTAssertEqual(desk.report.displayed.picker, picker)
        XCTAssertEqual(try seconds(3...4) { _ in .complete }, [3])
        XCTAssertEqual(desk.report.picker, picker)
        XCTAssertEqual(desk.report.displayed.access, access)

        desk.refresh()
        _ = try seconds(5...49) { _ in .withoutChoices }
        XCTAssertEqual(desk.report.displayed.picker, picker)
        _ = try seconds(50...50) { _ in .withoutChoices }
        XCTAssertNil(desk.report.displayed.picker, "shown although nobody confirms them")
    }

    /// Back to a version that doesn't know them. It says so before or after
    /// its answer without them.
    func testAIChoicesLeaveTheScreenWithAnOldVersion() throws {
        for before in [true, false] {
            try connect(as: try AssistantIdentity(id: "work", generation: "two", key: key))
            _ = try seconds(0...0) { _ in .complete }
            desk.refresh()
            if before { desk.computer(ignoresQuestions: false, hasNoList: true) }
            XCTAssertEqual(desk.report.displayed.picker, picker)
            _ = try seconds(1...1) { _ in .withoutChoices }
            if !before { desk.computer(ignoresQuestions: false, hasNoList: true) }
            XCTAssertNil(desk.report.displayed.picker)
        }
    }
}
