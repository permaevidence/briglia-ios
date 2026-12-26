import BrigliaLink
import Foundation
import XCTest

/// Two fronts on the same in-memory relay. Selection here is just which
/// front the caller uses. The assistants are the test peers.
final class ChatFrontEnrollmentTests: XCTestCase {
    @MainActor
    private final class Endpoint {
        let keys = MemoryKeyStore()
        let disk = MemoryDisk()
        let slot: LinkSlot
        let url: URL
        let world: TestWorld
        let hop: ManualHop
        var front: ChatFront!

        init(_ slot: LinkSlot, in root: URL, world: TestWorld, hop: ManualHop) {
            self.slot = slot
            url = root.appendingPathComponent(slot.id + ".sqlite")
            self.world = world
            self.hop = hop
            open(preparing: true)
        }

        func store(preparing: Bool = false) -> SQLiteChatStore {
            SQLiteChatStore(url: url, clock: world.clock, slot: slot, preparing: preparing)
        }

        func open(preparing: Bool = false) {
            var configuration = PhoneHost.Configuration()
            configuration.slot = slot
            configuration.runsTicker = false
            configuration.assistantDiscovery = true
            front = ChatFront(hop: { [hop] in hop.add($0) }) { report in
                PhoneHost(keys: keys, storage: MemoryLinkStorage(disk: disk), chat: store(preparing: preparing),
                          factory: world.factory, clock: world.clock, configuration: configuration, report: report)
            }
        }

        var report: AssistantDesk.Report? { front.remote?.operations }
        var ready: Bool {
            front.snapshot.phase == .paired && front.snapshot.reconciled && front.snapshot.chatLoaded &&
                report?.access != nil && report?.refreshing == false && front.remote?.state != nil
        }

        func access() throws -> AssistantDesk.Access {
            let access = try XCTUnwrap(report?.access)
            XCTAssertEqual(access.owner.scope, front.scope)
            XCTAssertEqual(access.owner.scope.device, keys.current?.publicKey.hex)
            return access
        }

        func verify(_ identity: AssistantIdentity, device: LinkDevice, computer: LinkPublicKey,
                    excluding other: LinkPublicKey, replies: [Int64]) throws {
            let owner = try access().owner
            XCTAssertEqual(owner.scope.assistant, identity.key?.hex)
            XCTAssertEqual(owner.scope.device, device.key.hex)
            XCTAssertEqual(owner.pairing, device.pairingGeneration)
            XCTAssertEqual(keys.saves, 1)
            let database = store()
            let journal = try database.assistantJournal(owner)
            XCTAssertEqual(journal.computer, computer)
            XCTAssertEqual(journal.identity, identity)
            XCTAssertNil(journal.pending)
            XCTAssertNil(journal.receipt)
            XCTAssertTrue(journal.attempts.isEmpty)
            guard case .value(let rows) = database.rows(of: owner.scope.assistant),
                  case .value(let foreign) = database.rows(of: other.hex) else { throw TestFailure.injected }
            XCTAssertTrue(rows == front.rows)
            XCTAssertTrue(rows.allSatisfy { $0.scope == owner.scope && $0.kind == .text })
            XCTAssertEqual(rows.map(\.direction), replies.flatMap { _ in [ChatRow.Direction.outgoing, .incoming] })
            let incoming = rows.filter { $0.direction == .incoming }
            XCTAssertTrue(incoming.allSatisfy { $0.state == .shown && $0.role == "assistant" })
            XCTAssertEqual(incoming.compactMap(\.number), replies)
            XCTAssertEqual(front.snapshot.storedThrough, replies.last)
            XCTAssertEqual(device.acknowledged, replies.last)
            XCTAssertTrue(foreign.isEmpty)
        }
    }

    @MainActor
    private final class Exchange {
        let world: TestWorld
        let hop = ManualHop()
        let peer: PeerAssistant
        let directory: ComputerDirectory
        let main: Endpoint
        let extra: Endpoint
        var target: AssistantIdentity { directory.entries[1].identity }
        var commands: [ControlMessage] { world.act { _, peer, _ in peer.requests.filter { $0.has("operation") } } }

        init(root: URL) throws {
            let world = TestWorld(clock: ManualClock())
            self.world = world
            peer = world.addAssistant(name: "Work")
            let key = world.act { _, peer, _ in peer.publicKey }
            let other = world.act(on: peer) { peer, _ in peer.publicKey }
            let first = try AssistantIdentity(id: "default", generation: "one", key: key)
            let second = try AssistantIdentity(id: "work", generation: "two", key: other)
            directory = try ComputerDirectory(computer: key, revision: 3, name: "Desktop", reason: nil, entries: [
                .init(identity: first, character: .bree, name: "Bree", state: .free),
                .init(identity: second, character: .ginger, name: "Work", state: .free)
            ])
            main = Endpoint(.legacy, in: root, world: world, hop: hop)
            extra = Endpoint(.additional(other), in: root, world: world, hop: hop)
        }

        // Only a failure bound uses elapsed time. Link time advances explicitly.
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

        func pair(legacy: Bool) async throws {
            if !legacy {
                let json = directory.json
                world.act { _, peer, _ in peer.stateSections["assistants"] = .object([.init("computer", json)]) }
            }
            await main.front.host.start()
            await extra.front.host.start()
            let ticket = PairingTicket()
            main.front.pair(code: try world.offer(), ticket: ticket) { refusal in XCTAssertNil(refusal) }
            try await wait("main session and discovery") { main.ready && extra.front.hasReported }
            XCTAssertEqual(ticket.device, world.device?.key.hex)
            XCTAssertEqual(main.report?.directory, legacy ? nil : directory)
            try verifyUnpaired()
        }

        func stop() async throws {
            // Stop behind any submitted work, including a failed test's last send.
            let fronts: [ChatFront] = [main, extra].compactMap { $0.front }
            defer {
                main.front = nil
                extra.front = nil
                world.settle()
                XCTAssertEqual(world.connections, 0)
            }
            for front in fronts {
                front.onHost { host in await host.stop() }
            }
            do {
                try await wait("both hosts stopped") { fronts.allSatisfy(\.ended) }
            } catch {
                for front in fronts { await front.host.stop() }
                throw error
            }
        }

        func tearDown() async throws {
            let other = peer
            defer {
                world.act { _, main, _ in
                    other.stop()
                    main.stop()
                }
            }
            try await stop()
        }

        func verifyUnpaired() throws {
            XCTAssertEqual(extra.front.snapshot.phase, .unpaired)
            XCTAssertNil(extra.keys.current?.publicKey)
            XCTAssertEqual(extra.keys.saves, 0)
            XCTAssertNil(extra.front.scope)
            XCTAssertNil(extra.report?.access)
            XCTAssertTrue(extra.front.rows.isEmpty)
            XCTAssertTrue(world.act(on: peer) { peer, _ in peer.paired.isEmpty && peer.devices.isEmpty && peer.texts.isEmpty })
            guard case .value(let known) = extra.store().known() else { throw TestFailure.injected }
            XCTAssertTrue(known.isEmpty)
        }

        private var completion: Bool?
        private func enroll(_ access: AssistantDesk.Access, intent: EnrollmentIntent, refreshInQueue: Bool) async {
            if refreshInQueue {
                // This earlier job must enter MainActor. We stay on it through
                // the front's initial guard until it suspends to drain the queue.
                extra.front.onHost { [self] _ in await replaceReading(access, whileDraining: true) }
            }
            completion = await main.front.enrollAssistant(target, using: access, into: extra.front, intent: intent)
        }

        private func replaceReading(_ access: AssistantDesk.Access, whileDraining: Bool = false) async {
            world.clock.advance(seconds: 2)
            let admitted = await main.front.assistantIntent(.refresh, using: access)
            hop.run()
            XCTAssertTrue(admitted)
            XCTAssertNotEqual(main.report?.access, access)
            XCTAssertEqual(main.report?.access?.owner, access.owner)
            if whileDraining { XCTAssertNil(completion) }
        }

        func attempt(using access: AssistantDesk.Access, refreshInQueue: Bool = false,
                     drive: (EnrollmentIntent) async throws -> Void) async throws -> Bool {
            completion = nil
            let intent = EnrollmentIntent()
            async let child: Void = enroll(access, intent: intent, refreshInQueue: refreshInQueue)
            // A missing answer or a thrown fixture error must also wake the
            // host's event iterator. The scoped child is joined on every exit.
            defer { if completion == nil { intent.cancel() } }
            try await drive(intent)
            try await wait("front enrollment returned") { completion != nil }
            await child
            if refreshInQueue {
                // A failed host attempt cancels the intent. The front should
                // reject the changed reading before it even reaches that host.
                XCTAssertFalse(intent.cancelled)
            }
            return try XCTUnwrap(completion)
        }

        /// Both cases receive a real numbered receipt first. Only the live
        /// attempt should be able to consume the separate unnumbered grant.
        func exchange(replaceBeforeGrant: Bool) async throws -> LinkAssociation {
            let access = try main.access()
            let device = try XCTUnwrap(world.device)
            world.act { _, peer, _ in peer.answerRequests = false }
            var binding: LinkAssociation?
            let handed = try await attempt(using: access) { intent in
                try await wait("enrollment request") { commands.count == 1 && main.report?.enrolling == target }
                let request = try XCTUnwrap(commands.first)
                let operation = try AssistantOperation(request: request, assistant: directory.computer, pairing: access.owner.pairing)
                XCTAssertEqual(operation.target, target)
                XCTAssertEqual(operation.revision, directory.revision)
                let receipt = try AssistantOperationResult(for: operation, code: .applied, revision: directory.revision)
                let association = try LinkAssociation(request: request, result: receipt, main: device)
                binding = association
                XCTAssertEqual(association.mainPhone.hex, access.owner.scope.device)
                XCTAssertEqual(association.mainPairing, access.owner.pairing)
                XCTAssertNotEqual(association.device, device.key)
                let other = peer
                let grant = try world.act { _, main, now in
                    let offer = try other.delegatedOffer(association, main: main, now: now)
                    let grant = try AssistantEnrollment.grant(for: request, result: receipt, offer: offer, now: now)
                    try main.finishHeldOperation(request, result: receipt, now: now)
                    main.answerRequests = true
                    return grant
                }
                try await wait("receipt alone") { main.report?.enrollmentResult == receipt && main.front.snapshot.storedThrough == 1 }
                XCTAssertNil(completion)
                try verifyUnpaired()
                if replaceBeforeGrant {
                    await replaceReading(access)
                    try await wait("old enrollment withdrawn") {
                        main.ready && main.report?.directory == directory && completion != nil
                    }
                    XCTAssertTrue(intent.cancelled)
                }
                try world.act { _, peer, now in
                    try peer.deliverOperationControl(grant, to: device.key, now: now)
                    if replaceBeforeGrant {
                        try peer.deliverOperationControl(receipt.reply(to: request), to: device.key, now: now)
                        try peer.post("After withdrawal", now: now)
                    }
                }
            }
            XCTAssertEqual(handed, !replaceBeforeGrant)
            return try XCTUnwrap(binding)
        }

        func send(_ text: String, on front: ChatFront) async throws {
            let id = try XCTUnwrap(front.send(text))
            try await wait("outgoing item acknowledged") {
                front.sendsInFlight == 0 && front.rows.contains {
                    $0.localID == id.uuidString && $0.direction == .outgoing && $0.state == .accepted
                }
            }
        }

        func extraReply(_ text: String, number: Int64) async throws {
            try world.act(on: peer) { peer, now in try peer.post(text, now: now) }
            try await wait("extra reply acknowledged") {
                extra.front.snapshot.storedThrough == number &&
                    world.act(on: peer) { peer, _ in peer.devices.first?.acknowledged == number }
            }
        }

        func verifyJoined(_ binding: LinkAssociation, extraReplies: [Int64]) throws {
            let first = try XCTUnwrap(world.device)
            let second = try XCTUnwrap(world.act(on: peer) { peer, _ in peer.devices.first })
            XCTAssertNil(first.association)
            XCTAssertEqual(second.association, binding)
            XCTAssertEqual(second.key, binding.device)
            XCTAssertEqual(world.act { _, peer, _ in peer.paired.map(\.key) }, [first.key])
            XCTAssertEqual(world.act(on: peer) { peer, _ in peer.paired.map(\.key) }, [second.key])
            XCTAssertEqual(commands.count, 1)
            XCTAssertFalse(world.act(on: peer) { peer, _ in peer.requests.contains { $0.has("operation") } })
            XCTAssertEqual(main.report?.directory, directory)
            XCTAssertNil(extra.report?.directory)
            XCTAssertNil(main.report?.enrolling)
            XCTAssertNil(extra.report?.enrolling)
            // Position one on main is the public receipt. It never becomes a chat row.
            try main.verify(directory.entries[0].identity, device: first, computer: directory.computer,
                            excluding: try XCTUnwrap(target.key), replies: [2])
            try extra.verify(target, device: second, computer: directory.computer, excluding: directory.computer,
                             replies: extraReplies)
            XCTAssertEqual(main.front.rows.filter { $0.direction == .outgoing }.map(\.itemID), world.textIDs)
            XCTAssertEqual(extra.front.rows.filter { $0.direction == .outgoing }.map(\.itemID),
                           world.act(on: peer) { peer, _ in peer.textIDs })
        }
    }

    @MainActor
    private func paired(legacy: Bool = false) async throws -> Exchange {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let links = try Exchange(root: root)
        addTeardownBlock { try await links.tearDown() }
        try await links.pair(legacy: legacy)
        return links
    }

    @MainActor
    func testOnePairingEnrollsIndependentChatsAndBothResumeWithMainGoingOffline() async throws {
        let links = try await paired()
        let (world, main, extra) = (links.world, links.main, links.extra)
        let binding = try await links.exchange(replaceBeforeGrant: false)
        try await links.wait("extra paired and reconciled") { extra.ready && main.report?.enrolling == nil }
        let first = try main.access()
        let second = try extra.access()
        XCTAssertNotEqual(first.owner.scope, second.owner.scope)
        XCTAssertTrue(main.front.rows.isEmpty && extra.front.rows.isEmpty)

        let mainHistory: [ChatRow]
        let extraHistory: [ChatRow]
        do {
            var selected = try XCTUnwrap(main.front)
            try await links.send("For main", on: selected)
            try world.act { _, peer, now in try peer.loseFirstDelivery("Delayed main reply", now: now) }
            XCTAssertEqual(world.device?.counter, 2)
            selected = extra.front
            try await links.send("For extra", on: selected)
            try await links.extraReply("Extra reply", number: 1)
            XCTAssertTrue(main.front.rows.map(\.text) == ["For main"])
            world.clock.advance(seconds: Double(AssistantLink.resendSeconds))
            world.tickAssistants()
            try await links.wait("delayed reply acknowledged on main") {
                main.front.snapshot.storedThrough == 2 && world.device?.acknowledged == 2
            }
            XCTAssertTrue(selected.rows.map(\.text) == ["For extra", "Extra reply"])
            XCTAssertTrue(main.front.rows.map(\.text) == ["For main", "Delayed main reply"])
            XCTAssertTrue(world.texts == ["For main"])
            XCTAssertTrue(world.act(on: links.peer) { peer, _ in peer.texts == ["For extra"] })
            try links.verifyJoined(binding, extraReplies: [1])
            mainHistory = main.front.rows
            extraHistory = extra.front.rows
            try await links.stop()
            XCTAssertNil(selected.send("Ended"))
        }

        main.open()
        extra.open()
        await main.front.host.start()
        await extra.front.host.start()
        try await links.wait("two resumed sessions") { main.ready && extra.ready }
        XCTAssertEqual(try main.access().owner, first.owner)
        XCTAssertEqual(try extra.access().owner, second.owner)
        XCTAssertNotEqual(try main.access(), first)
        XCTAssertNotEqual(try extra.access(), second)
        XCTAssertNil(main.report?.enrollmentResult)
        XCTAssertTrue(main.front.rows == mainHistory && extra.front.rows == extraHistory)
        try links.verifyJoined(binding, extraReplies: [1])

        world.act { _, peer, _ in peer.stop() }
        try await links.send("Main is offline", on: extra.front)
        try await links.extraReply("Still connected", number: 2)
        XCTAssertFalse(world.act { _, peer, _ in peer.isRunning })
        XCTAssertTrue(world.texts == ["For main"])
        XCTAssertTrue(world.act(on: links.peer) { peer, _ in peer.texts == ["For extra", "Main is offline"] })
        XCTAssertTrue(main.front.rows == mainHistory)
        XCTAssertTrue(extra.front.rows.map(\.text) == ["For extra", "Extra reply", "Main is offline", "Still connected"])
        try links.verifyJoined(binding, extraReplies: [1, 2])
    }

    @MainActor
    func testReplacementWhileExtraQueueDrainsRejectsTheOriginalAccess() async throws {
        let links = try await paired()
        let original = try links.main.access()
        let handed = try await links.attempt(using: original, refreshInQueue: true) { _ in }
        XCTAssertFalse(handed)
        try await links.wait("replacement directory") { links.main.ready && links.main.report?.directory == links.directory }
        XCTAssertNotEqual(try links.main.access(), original)
        XCTAssertTrue(links.commands.isEmpty)
        try links.verifyUnpaired()
    }

    @MainActor
    func testReplacedReadingCannotRedeemLateGrantOrRepeatedReceipt() async throws {
        let links = try await paired()
        _ = try await links.exchange(replaceBeforeGrant: true)
        try await links.wait("late controls followed by chat") { links.main.front.snapshot.storedThrough == 3 }
        XCTAssertNil(links.main.report?.enrolling)
        XCTAssertNil(links.main.report?.enrollmentResult)
        XCTAssertTrue(links.main.front.rows.map(\.text) == ["After withdrawal"])
        XCTAssertEqual(links.commands.count, 1)
        try links.verifyUnpaired()
    }

    @MainActor
    func testLegacyMainStillChatsWithoutEnrollmentAuthority() async throws {
        let links = try await paired(legacy: true)
        let handed = try await links.attempt(using: links.main.access()) { _ in }
        XCTAssertFalse(handed)
        try await links.send("Ordinary chat", on: links.main.front)
        XCTAssertEqual(links.world.texts, ["Ordinary chat"])
        XCTAssertEqual(links.main.front.rows.map(\.text), ["Ordinary chat"])
        XCTAssertTrue(links.commands.isEmpty)
        try links.verifyUnpaired()
    }
}
