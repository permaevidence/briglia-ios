import BrigliaLink
import Foundation
import XCTest

final class FirstKeyEnrollmentTests: XCTestCase {
    @MainActor
    private final class Endpoint {
        let keys = MemoryKeyStore()
        let disk = MemoryDisk()
        let front: ChatFront
        var report: AssistantDesk.Report? { front.remote?.operations }

        init(_ slot: LinkSlot, world: TestWorld, hop: ManualHop) throws {
            // SQLiteChatStore passes url.path directly to sqlite3_open_v2.
            // Refuse to run if Foundation would turn this into a filename.
            guard let url = URL(string: "%3Amemory%3A"), url.path == ":memory:" else { throw TestFailure.injected }
            let storage = MemoryLinkStorage(disk: disk)
            if let assistant = slot.assistant {
                var link = PhoneLink(device: assistant, storage: storage)
                link.start()
                guard !link.forget(now: world.clock.current).isEmpty else { throw TestFailure.injected }
            }
            var configuration = PhoneHost.Configuration()
            configuration.slot = slot
            configuration.runsTicker = false
            configuration.assistantDiscovery = true
            let keys = self.keys
            front = ChatFront(hop: { hop.add($0) }) { report in
                PhoneHost(keys: keys, storage: storage,
                          chat: SQLiteChatStore(url: url, clock: world.clock, slot: slot, preparing: true),
                          factory: world.factory, clock: world.clock, configuration: configuration, report: report)
            }
        }
    }

    private struct Reply {
        let request: ControlMessage
        let result: AssistantOperationResult
        let association: LinkAssociation
        let grant: ControlMessage
    }

    @MainActor
    private final class Exchange {
        let world: TestWorld
        let peer: PeerAssistant
        let hop = ManualHop()
        let main: Endpoint
        let extra: Endpoint
        let directory: ComputerDirectory
        let resolved: AssistantIdentity
        let initialLink: [UInt8]?
        var existingDevice: LinkPublicKey?
        let intent = EnrollmentIntent()
        var target: AssistantIdentity { directory.entries[1].identity }
        var commands: [ControlMessage] { world.act { _, peer, _ in peer.requests.filter { $0.has("operation") } } }
        var resolutions: [AssistantOperationResult] = []
        var selected = true
        var completion: Bool?
        var whenResolving: (@MainActor (Exchange) -> Void)?

        init(state: ComputerDirectory.State, another: Bool, conflict: Bool, wrongSlot: Bool) throws {
            let world = TestWorld(clock: ManualClock())
            self.world = world
            let other = world.addAssistant(name: "Work")
            peer = other
            let computer = world.act { _, peer, _ in peer.publicKey }
            let key = world.act(on: other) { peer, _ in peer.publicKey }
            let first = try AssistantIdentity(id: "default", generation: "one", key: computer)
            let second = try AssistantIdentity(id: "work", generation: "two", key: nil)
            resolved = try AssistantIdentity(id: second.id, generation: second.generation, key: key)
            var rows: [ComputerDirectory.Entry] = try [
                .init(identity: first, character: .bree, name: "Bree", state: .free),
                .init(identity: second, character: .ginger, name: "Work", state: state)
            ]
            if another || conflict {
                let third = try AssistantIdentity(id: "third", generation: "three", key: conflict ? key : nil)
                rows.append(try .init(identity: third, character: .tofu, name: "Other", state: .working))
            }
            directory = try ComputerDirectory(computer: computer, revision: 3, name: "Desktop", reason: nil, entries: rows)
            main = try Endpoint(.legacy, world: world, hop: hop)
            extra = try Endpoint(.additional(wrongSlot ? computer : key), world: world, hop: hop)
            initialLink = extra.disk.bytes(.app)
        }

        func wait(_ event: String, until condition: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            repeat {
                hop.run()
                if condition() { return }
                await Task.yield()
            } while clock.now < deadline
            throw Checks.Failed(failures: [event])
        }

        func start() async throws {
            let json = directory.json
            world.act { _, peer, _ in peer.stateSections["assistants"] = .object([.init("computer", json)]) }
            await main.front.host.start()
            await extra.front.host.start()
            main.front.pair(code: try world.offer()) { XCTAssertNil($0) }
            try await wait("authenticated main and complete roster") {
                main.report?.access != nil && main.report?.directory == directory && main.report?.refreshing == false &&
                    extra.front.snapshot.phase == .unpaired
            }
            world.act { _, peer, _ in peer.answerRequests = false }
            untouched()
        }

        func stop() async throws {
            intent.cancel()
            let other = peer
            defer {
                world.act { _, main, _ in other.stop(); main.stop() }
                world.settle()
                XCTAssertEqual(world.connections, 0)
            }
            for front in [main.front, extra.front] {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    front.onHost { host in await host.stop(); done.resume() }
                }
            }
            hop.run()
            XCTAssertTrue(main.front.ended && extra.front.ended)
        }

        func untouched() {
            XCTAssertEqual(extra.keys.saves, existingDevice == nil ? 0 : 1)
            XCTAssertEqual(extra.keys.current?.publicKey, existingDevice)
            XCTAssertTrue(initialLink != nil && extra.disk.bytes(.app) == initialLink)
            XCTAssertEqual(extra.disk.saves, 1)
            XCTAssertTrue(extra.front.rows.isEmpty)
            XCTAssertTrue(world.act(on: peer) { peer, _ in peer.devices.isEmpty && peer.paired.isEmpty })
            XCTAssertEqual(main.keys.saves, 1)
        }

        func reply(revision: Int64? = nil) throws -> Reply {
            let request = try XCTUnwrap(commands.first)
            let device = try XCTUnwrap(world.device)
            let operation = try AssistantOperation(request: request, assistant: directory.computer, pairing: device.pairingGeneration)
            XCTAssertEqual(operation.target, target)
            XCTAssertNil(operation.target.key)
            XCTAssertEqual(operation.revision, directory.revision)
            let result = try AssistantOperationResult(for: operation, code: .applied, resolved: resolved,
                                                      revision: revision ?? directory.revision)
            let association = try LinkAssociation(request: request, result: result, main: device)
            let other = peer
            let grant = try world.act { _, main, now in
                let offer = try other.delegatedOffer(association, main: main, now: now)
                return try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: now)
            }
            return Reply(request: request, result: result, association: association, grant: grant)
        }

        func receipt(_ reply: Reply, replacing result: AssistantOperationResult? = nil) throws {
            try world.act { _, main, now in
                try main.finishHeldOperation(reply.request, result: result ?? reply.result, now: now)
                main.answerRequests = true
            }
        }

        func grant(_ reply: Reply, barrier: Bool = false) throws {
            try world.act { _, main, now in
                try main.deliverOperationControl(reply.grant, to: reply.association.mainPhone, now: now)
                if barrier { try main.post("Barrier", now: now) }
            }
        }

        func both(_ reply: Reply) throws {
            try receipt(reply)
            try grant(reply)
        }

        func refresh(_ access: AssistantDesk.Access) async {
            let accepted = await main.front.assistantIntent(.refresh, using: access)
            XCTAssertTrue(accepted)
        }

        func rediscover(_ identity: AssistantIdentity) async throws -> ComputerDirectory? {
            let row = directory.entries[1]
            let replacement = try ComputerDirectory.Entry(identity: identity, character: row.character, name: row.name, state: row.state)
            let next = try ComputerDirectory(computer: directory.computer, revision: directory.revision,
                                             name: directory.name, reason: nil, entries: [directory.entries[0], replacement])
            world.act { _, peer, _ in peer.stateSections["assistants"] = .object([.init("computer", next.json)]) }
            let old = try XCTUnwrap(main.report?.access)
            world.clock.advance(seconds: 2)
            await refresh(old)
            try await wait("new roster reading") { main.report?.access != old && main.report?.refreshing == false }
            return main.report?.directory
        }

        func picker(for identity: AssistantIdentity) throws -> PickerSnapshot {
            let context = try PickerBasis(computer: directory.computer, target: identity, basis: String(repeating: "a", count: 64))
            let model = try PickerModel(id: "vendor/current", label: "Current", efforts: [.high], defaultEffort: .high, host: .automatic)
            let provider = try PickerProvider(id: "openrouter", label: "OpenRouter", model: model.id, effort: .high, models: [model])
            let snapshot = try PickerSnapshot(context: context, providers: [provider], active: provider.id)
            world.act(on: peer) { peer, _ in peer.stateSections["providers"] = .object([.init("picker", snapshot.json)]) }
            return snapshot
        }

        /// Two questions of the same kind keep a second's distance.
        private func askAgain(_ access: AssistantDesk.Access) async {
            world.clock.advance(seconds: 2)
            await refresh(access)
            world.clock.advance(seconds: 1)
            await main.front.host.tick()
        }

        /// The first assistant has AI choices. Asked again, the computer sends
        /// its list and never says anything about them.
        func leaveTheAIQuestionOpen() async throws {
            let context = try PickerBasis(computer: directory.computer, target: directory.entries[0].identity,
                                          basis: String(repeating: "b", count: 64))
            let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
            let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
            let choices = try PickerSnapshot(context: context, providers: [provider], active: provider.id)
            world.act { _, peer, _ in
                peer.stateSections["providers"] = .object([.init("picker", choices.json)])
                peer.answerRequests = true
            }
            let first = try XCTUnwrap(main.report?.access)
            await askAgain(first)
            try await wait("the list and the AI choices") {
                main.report?.access != first && main.report?.directory == directory && main.report?.picker == choices
            }
            world.act { _, peer, _ in peer.answerRequests = false }
            let second = try XCTUnwrap(main.report?.access)
            await askAgain(second)
            try await wait("both questions") {
                world.act { _, peer, _ -> Bool in
                    let open = peer.requests.filter { request in peer.heldRequests.contains { $0.itemID == request.requestID } }
                    return open.contains(where: AssistantDiscovery.wantsDirectory) && open.contains(where: AssistantDiscovery.wantsPicker)
                }
            }
            world.act { _, peer, now in peer.answerHeldRequests(now: now) { !AssistantDiscovery.wantsPicker($0) } }
            try await wait("the list alone") { main.report?.access != second && main.report?.directory == directory }
            XCTAssertNil(main.report?.picker)
            XCTAssertEqual(main.report?.refreshing, true)
        }

        private func enroll(_ target: AssistantIdentity, using access: AssistantDesk.Access, intent: EnrollmentIntent) async {
            completion = await main.front.enrollFirstKey(target, using: access, intent: intent) { [self] result in
                resolutions.append(result)
                untouched()
                whenResolving?(self)
                return .init(front: extra.front, isCurrent: { [self] in selected })
            }
        }

        func refuse(_ target: AssistantIdentity, using access: AssistantDesk.Access) async throws {
            completion = nil
            let unused = EnrollmentIntent()
            async let child: Void = enroll(target, using: access, intent: unused)
            defer { unused.cancel() }
            try await wait("refusal before enqueue") { completion != nil || !commands.isEmpty }
            unused.cancel()
            await child
            XCTAssertEqual(completion, false)
            XCTAssertTrue(commands.isEmpty && resolutions.isEmpty)
            untouched()
        }

        func attempt(revision: Int64? = nil, succeeds: Bool = false, expectsResolution: Bool = false,
                     drive: (Reply) async throws -> Void) async throws {
            let access = try XCTUnwrap(main.report?.access)
            async let child: Void = enroll(target, using: access, intent: intent)
            defer { if completion == nil { intent.cancel() } }
            try await wait("one unkeyed operation") { commands.count == 1 && main.report?.enrolling == target }
            untouched()
            let reply = try self.reply(revision: revision)
            try await drive(reply)
            try await wait("enrollment settled") { completion != nil }
            await child
            XCTAssertEqual(completion, succeeds)
            XCTAssertEqual(commands.count, 1)
            XCTAssertNil(main.report?.enrolling)
            XCTAssertNil(main.report?.pending)
            XCTAssertNil(main.report?.receipt)
            XCTAssertEqual(resolutions, succeeds || expectsResolution || whenResolving != nil ? [reply.result] : [])
            if succeeds {
                try await wait("extra authenticated under the reserved device") {
                    extra.front.snapshot.reconciled && extra.report?.access != nil && extra.report?.refreshing == false
                }
                XCTAssertEqual(extra.keys.saves, 1)
                XCTAssertEqual(extra.keys.current?.publicKey, reply.association.device)
                XCTAssertEqual(world.act(on: peer) { peer, _ in peer.devices.first?.association }, reply.association)
                XCTAssertEqual(extra.front.scope?.assistant, resolved.key?.hex)
                XCTAssertEqual(main.keys.current?.publicKey, reply.association.mainPhone)
                XCTAssertTrue(extra.front.rows.isEmpty)
            } else {
                XCTAssertTrue(intent.cancelled)
                untouched()
            }
            let payload = try XCTUnwrap(reply.grant.value("grant")?.member("offer")?.stringValue)
            for endpoint in [main, extra] {
                XCTAssertFalse(String(decoding: endpoint.disk.bytes(.app) ?? [], as: UTF8.self).contains(payload))
                XCTAssertTrue(endpoint.front.rows.allSatisfy { $0.kind == .text && !$0.text.contains(payload) })
            }
        }
    }

    @MainActor
    private func paired(_ state: ComputerDirectory.State = .free, another: Bool = false,
                        conflict: Bool = false, wrongSlot: Bool = false) async throws -> Exchange {
        let links = try Exchange(state: state, another: another, conflict: conflict, wrongSlot: wrongSlot)
        addTeardownBlock { try await links.stop() }
        try await links.start()
        return links
    }

    @MainActor
    func testReceiptThenGrantBindsOnlyTheResolvedGenerationInSQLite() async throws {
        let links = try await paired()
        // The extra offers an otherwise valid picker for a different generation.
        // It must be rejected against the pin read from its own SQLite journal.
        let other = try AssistantIdentity(id: "work", generation: "old", key: links.resolved.key)
        _ = try links.picker(for: other)
        try await links.attempt(succeeds: true) { reply in
            try links.receipt(reply)
            try await links.wait("public receipt alone") { links.main.report?.enrollmentResult == reply.result }
            XCTAssertTrue(links.resolutions.isEmpty)
            links.untouched()
            try links.grant(reply)
        }
        XCTAssertNil(links.extra.report?.picker)
        let valid = try links.picker(for: links.resolved)
        let access = try XCTUnwrap(links.extra.report?.access)
        links.world.clock.advance(seconds: 2)
        let refreshed = await links.extra.front.assistantIntent(.refresh, using: access)
        XCTAssertTrue(refreshed)
        try await links.wait("picker for the exact generation") { links.extra.report?.picker == valid }
    }

    @MainActor
    func testOnlyTheProvenKeyCanBeRediscoveredAtTheSameRevision() async throws {
        let links = try await paired()
        try await links.attempt(succeeds: true) { try links.both($0) }
        XCTAssertNil(links.main.report?.directory)
        let stale = try await links.rediscover(links.target)
        XCTAssertNil(stale)
        let other = links.world.addAssistant(name: "Other")
        defer { links.world.act(on: other) { peer, _ in peer.stop() } }
        let key = links.world.act(on: other) { peer, _ in peer.publicKey }
        let changed = try AssistantIdentity(id: links.target.id, generation: links.target.generation, key: key)
        let conflict = try await links.rediscover(changed)
        XCTAssertNil(conflict)
        let exact = try await links.rediscover(links.resolved)
        XCTAssertEqual(exact?.entries.last?.identity, links.resolved)
        XCTAssertEqual(exact?.revision, links.directory.revision)
    }

    @MainActor
    func testGrantThenReceiptUsesOneDeviceAndIgnoresReplays() async throws {
        let links = try await paired(.working)
        try await links.attempt(succeeds: true) { reply in
            try links.grant(reply, barrier: true)
            try await links.wait("early grant processed") { links.main.front.snapshot.storedThrough == 1 }
            XCTAssertNil(links.main.report?.enrollmentResult)
            XCTAssertTrue(links.resolutions.isEmpty)
            links.untouched()
            try links.receipt(reply)
            try await links.wait("handoff") { links.completion != nil }
            try links.grant(reply)
            try links.world.act { _, peer, now in
                try peer.deliverOperationControl(reply.result.reply(to: reply.request), to: reply.association.mainPhone, now: now)
                try peer.post("After replay", now: now)
            }
            try await links.wait("replays passed") { links.main.front.snapshot.storedThrough == 4 }
            XCTAssertTrue(links.main.front.rows.map(\.text) == ["Barrier", "After replay"])
        }
    }

    @MainActor
    func testUnreachableRowsNeverRequestAKey() async throws {
        for state in [ComputerDirectory.State.off, .unknown] {
            let links = try await paired(state)
            let access = try XCTUnwrap(links.main.report?.access)
            try await links.refuse(links.target, using: access)
        }
    }

    @MainActor
    func testAnotherNewAssistantDoesNotBlockTheRequestedOne() async throws {
        let links = try await paired(another: true)
        try await links.attempt(succeeds: true) { try links.both($0) }
    }

    /// The clock stands still: it doesn't get its chat only because the
    /// question for the AI choices was given up.
    @MainActor
    func testANewAssistantGetsItsChatWhileTheAIChoicesAreAskedFor() async throws {
        let links = try await paired()
        try await links.leaveTheAIQuestionOpen()
        try await links.attempt(succeeds: true) { try links.both($0) }
    }

    @MainActor
    func testOriginalKeyedEntryPointAndUnintendedTargetsStayClosed() async throws {
        let links = try await paired()
        let access = try XCTUnwrap(links.main.report?.access)
        let handed = await links.main.front.enrollAssistant(links.target, using: access, into: links.extra.front,
                                                           intent: EnrollmentIntent())
        XCTAssertFalse(handed)
        let wrong = try AssistantIdentity(id: links.target.id, generation: "replacement", key: nil)
        for target in [wrong, links.directory.entries[0].identity, links.resolved] {
            try await links.refuse(target, using: access)
        }
        XCTAssertTrue(links.commands.isEmpty)
        links.untouched()
    }

    @MainActor
    func testMatchingHalvesCannotBorrowAnotherRowsKey() async throws {
        let links = try await paired(conflict: true)
        try await links.attempt { try links.both($0) }
    }

    @MainActor
    func testMatchingHalvesAtANewerRevisionAreRefused() async throws {
        let links = try await paired()
        try await links.attempt(revision: links.directory.revision + 1) { try links.both($0) }
    }

    @MainActor
    func testEarlyGrantAndReceiptResolvingDifferentKeysFailClosed() async throws {
        let links = try await paired()
        let third = links.world.addAssistant(name: "Other")
        defer { links.world.act(on: third) { peer, _ in peer.stop() } }
        let key = links.world.act(on: third) { peer, _ in peer.publicKey }
        let other = try AssistantIdentity(id: links.target.id, generation: links.target.generation, key: key)
        try await links.attempt { reply in
            let operation = try AssistantOperation(request: reply.request)
            let conflicting = try AssistantOperationResult(for: operation, code: .applied, resolved: other,
                                                           revision: links.directory.revision)
            try links.grant(reply, barrier: true)
            try await links.wait("first key proposed") { links.main.front.snapshot.storedThrough == 1 }
            try links.receipt(reply, replacing: conflicting)
        }
    }

    @MainActor
    func testLostGrantExpiresAndLateGrantCannotResume() async throws {
        let links = try await paired()
        try await links.attempt { reply in
            try links.receipt(reply)
            try await links.wait("receipt without grant") { links.main.report?.enrollmentResult == reply.result }
            links.world.clock.advance(seconds: 60)
            await links.main.front.host.tick()
            try await links.wait("expired") { links.completion != nil }
            try links.grant(reply, barrier: true)
            try await links.wait("late grant passed") { links.main.front.snapshot.storedThrough == 2 }
        }
    }

    @MainActor
    func testGrantWithoutReceiptCannotSurviveMainRemoval() async throws {
        let links = try await paired()
        try await links.attempt { reply in
            try links.grant(reply, barrier: true)
            try await links.wait("missing receipt") { links.main.front.snapshot.storedThrough == 1 }
            try links.world.act { _, peer, now in try peer.unpair(reply.association.mainPhone, now: now) }
            try await links.wait("main removed") { links.main.front.snapshot.phase == .unpaired }
        }
    }

    @MainActor
    func testSessionLossAfterReceiptCannotAuthorizeAnExtra() async throws {
        let links = try await paired()
        try await links.attempt { reply in
            try links.receipt(reply)
            try await links.wait("receipt on original session") { links.main.report?.enrollmentResult != nil }
            links.world.setOffline(true)
            links.world.dropConnections()
            try await links.wait("main session closed") { links.main.report?.access == nil }
        }
    }

    @MainActor
    func testMainRefreshInsideDestinationQueueInvalidatesBothHalves() async throws {
        let links = try await paired()
        let access = try XCTUnwrap(links.main.report?.access)
        links.whenResolving = { exchange in
            exchange.extra.front.onHost { _ in await exchange.refresh(access) }
        }
        try await links.attempt { try links.both($0) }
        XCTAssertNotEqual(links.main.report?.access, access)
    }

    @MainActor
    func testSwitchedDestinationWhileDrainingCannotRedeem() async throws {
        let links = try await paired()
        links.whenResolving = { exchange in
            exchange.extra.front.onHost { _ in await MainActor.run { exchange.selected = false } }
        }
        try await links.attempt { try links.both($0) }
        XCTAssertFalse(links.selected)
    }

    @MainActor
    func testDeadlineRecheckedAfterDrainWithoutATick() async throws {
        let links = try await paired()
        links.whenResolving = { exchange in
            let clock = exchange.world.clock
            exchange.extra.front.onHost { _ in clock.advance(seconds: 60) }
        }
        try await links.attempt { try links.both($0) }
    }

    @MainActor
    func testCancellationDoesNotWaitForBlockedDestinationQueue() async throws {
        let links = try await paired()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        links.whenResolving = { exchange in
            exchange.extra.front.onHost { _ in
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
        try await links.attempt { reply in
            try links.both(reply)
            try await links.wait("resolver entered") { !links.resolutions.isEmpty }
            links.intent.cancel()
        }
    }

    @MainActor
    func testStoppedDestinationIsNeverBound() async throws {
        let links = try await paired()
        links.whenResolving = { exchange in
            exchange.extra.front.onHost { host in await host.stop() }
        }
        try await links.attempt { try links.both($0) }
        XCTAssertTrue(links.extra.front.ended)
    }

    @MainActor
    func testVacantSlotForADifferentKeyIsRefused() async throws {
        let links = try await paired(wrongSlot: true)
        try await links.attempt(expectsResolution: true) { try links.both($0) }
    }

    @MainActor
    func testUnreadableKeyStoreAfterDrainIsNotVacancy() async throws {
        let links = try await paired()
        links.whenResolving = { exchange in
            let keys = exchange.extra.keys
            exchange.extra.front.onHost { _ in keys.setUnreadable(true) }
        }
        try await links.attempt { try links.both($0) }
    }

    @MainActor
    func testDeviceInstalledSinceTheLastVacantReportSurvives() async throws {
        let links = try await paired()
        var entropy = SystemEntropy()
        let occupied = LinkSecretKey.generate(entropy: &entropy)
        try links.extra.keys.save(occupied)
        links.existingDevice = occupied.publicKey
        try await links.attempt(expectsResolution: true) { try links.both($0) }
    }

    @MainActor
    func testCancellingTheEnrollmentTaskInsideResolverStopsHandoff() async throws {
        let links = try await paired()
        links.whenResolving = { _ in
            // Only the structured child executing the resolver is cancelled.
            withUnsafeCurrentTask { task in task?.cancel() }
        }
        try await links.attempt { try links.both($0) }
    }

    @MainActor
    private final class ResolutionGate {
        var resumeResolver = false
        var queueEntered = false
        var releaseQueue = false
        var consulted = false

        func holdQueue(_ links: Exchange) async {
            queueEntered = true
            do { try await links.wait("release destination queue") { releaseQueue } }
            catch { XCTFail("Destination queue was never released") }
        }

        func enroll(_ links: Exchange, using access: AssistantDesk.Access, provideDestination: Bool) async {
            links.completion = await links.main.front.enrollFirstKey(
                links.target, using: access, intent: links.intent
            ) { [self] result in
                links.resolutions.append(result)
                do { try await links.wait("resume resolver") { resumeResolver } }
                catch {
                    XCTFail("Resolver was never resumed")
                    return nil
                }
                guard provideDestination else { return nil }
                return .init(front: links.extra.front, isCurrent: { [self] in
                    consulted = true
                    return links.selected
                })
            }
        }
    }

    // Both gates use the fixture's bounded wait. A rejected resolution must
    // finish while unrelated work still owns the destination queue.
    @MainActor
    private func resolve(_ links: Exchange, provideDestination: Bool = true, succeeds: Bool = false,
                         whileDraining: (() -> Void)? = nil,
                         whileSuspended: () async throws -> Void) async throws {
        let access = try XCTUnwrap(links.main.report?.access)
        let gate = ResolutionGate()
        async let child: Void = gate.enroll(links, using: access, provideDestination: provideDestination)
        defer {
            gate.resumeResolver = true
            gate.releaseQueue = true
            if links.completion == nil { links.intent.cancel() }
        }
        try await links.wait("first-key request") { links.commands.count == 1 && links.main.report?.enrolling == links.target }
        let reply = try links.reply()
        try links.receipt(reply)
        try await links.wait("matched receipt") { links.main.report?.enrollmentResult == reply.result }
        XCTAssertTrue(links.resolutions.isEmpty)
        try links.grant(reply)
        try await links.wait("resolver suspended") { links.resolutions == [reply.result] }
        links.extra.front.onHost { _ in await gate.holdQueue(links) }
        try await links.wait("destination queue occupied") { gate.queueEntered }
        try await whileSuspended()
        XCTAssertNil(links.completion)
        XCTAssertFalse(gate.consulted)
        links.untouched()
        gate.resumeResolver = true
        if succeeds || whileDraining != nil {
            try await links.wait("current destination selected") { gate.consulted }
            XCTAssertNil(links.completion)
            links.untouched()
            whileDraining?()
            gate.releaseQueue = true
        }
        try await links.wait("resolution settled") { links.completion != nil }
        await child
        XCTAssertEqual(links.completion, succeeds)
        XCTAssertEqual(links.resolutions, [reply.result])
        XCTAssertEqual(links.commands.count, 1)
        XCTAssertNil(links.main.report?.enrolling)
        XCTAssertNil(links.main.report?.pending)
        XCTAssertNil(links.main.report?.receipt)
        if succeeds {
            try await links.wait("resolved extra authenticated") {
                links.extra.front.snapshot.reconciled && links.extra.report?.access != nil
            }
            XCTAssertEqual(links.extra.keys.saves, 1)
            XCTAssertEqual(links.extra.keys.current?.publicKey, reply.association.device)
            XCTAssertEqual(links.world.act(on: links.peer) { peer, _ in peer.devices.first?.association }, reply.association)
            XCTAssertEqual(links.extra.front.scope?.assistant, links.resolved.key?.hex)
        } else {
            XCTAssertTrue(links.intent.cancelled)
            XCTAssertEqual(gate.consulted, !links.selected || whileDraining != nil)
            links.untouched()
        }
        let payload = try XCTUnwrap(reply.grant.value("grant")?.member("offer")?.stringValue)
        for endpoint in [links.main, links.extra] {
            XCTAssertFalse(String(decoding: endpoint.disk.bytes(.app) ?? [], as: UTF8.self).contains(payload))
            XCTAssertTrue(endpoint.front.rows.allSatisfy { $0.kind == .text && !$0.text.contains(payload) })
        }
    }

    @MainActor
    func testAsyncResolveHandsOffOnlyAfterInspectionAndDrain() async throws {
        let links = try await paired(.working)
        try await resolve(links, succeeds: true) {}
        let directory = try await links.rediscover(links.resolved)
        XCTAssertEqual(directory?.entries.last?.identity, links.resolved)
    }

    @MainActor
    func testAsyncResolveNilRefusesHandoff() async throws {
        let links = try await paired()
        try await resolve(links, provideDestination: false) {}
        XCTAssertEqual(links.main.report?.directory, links.directory)
    }

    @MainActor
    func testAsyncResolveUnreadableMainProofDoesNotConsultDestination() async throws {
        let links = try await paired()
        defer { links.main.keys.setUnreadable(false) }
        try await resolve(links) {
            // The front still has its original reading. Only the host's
            // durable check can detect this before the queue is released.
            links.main.keys.setUnreadable(true)
            XCTAssertNotNil(links.main.report?.access)
            XCTAssertFalse(links.intent.cancelled)
        }
    }

    @MainActor
    func testAsyncResolveSessionLossRefusesDestination() async throws {
        let links = try await paired()
        try await resolve(links) {
            links.world.setOffline(true)
            links.world.dropConnections()
            try await links.wait("original session lost") { links.main.report?.access == nil }
        }
    }

    @MainActor
    func testAsyncResolveMainRemovalRefusesDestination() async throws {
        let links = try await paired()
        try await resolve(links) {
            let device = try XCTUnwrap(links.world.device)
            try links.world.act { _, peer, now in try peer.unpair(device.key, now: now) }
            try await links.wait("phone removed") { links.main.front.snapshot.phase == .unpaired }
        }
    }

    @MainActor
    func testAsyncResolveReplacedReadingRefusesDestination() async throws {
        let links = try await paired()
        let access = try XCTUnwrap(links.main.report?.access)
        try await resolve(links) {
            await links.refresh(access)
            try await links.wait("reading replaced") { links.main.report?.access != access }
        }
    }

    @MainActor
    func testAsyncResolveExpiryWithoutTickRefusesDestination() async throws {
        let links = try await paired()
        try await resolve(links) { links.world.clock.advance(seconds: 60) }
    }

    @MainActor
    func testAsyncResolveWithdrawalRefusesDestination() async throws {
        let links = try await paired()
        try await resolve(links) { links.intent.cancel() }
    }

    @MainActor
    func testAsyncResolveChangedSelectionDoesNotWaitForQueue() async throws {
        let links = try await paired()
        try await resolve(links) { links.selected = false }
    }

    @MainActor
    func testAsyncResolveRechecksMainProofAfterDrain() async throws {
        let links = try await paired()
        defer { links.main.keys.setUnreadable(false) }
        try await resolve(links, whileDraining: { links.main.keys.setUnreadable(true) }) {}
    }

    @MainActor
    func testAsyncResolveStillAcceptsSynchronousResolver() async throws {
        let links = try await paired()
        try await links.attempt(succeeds: true) { try links.both($0) }
        XCTAssertEqual(links.resolutions.first?.target, links.resolved)
    }
}
