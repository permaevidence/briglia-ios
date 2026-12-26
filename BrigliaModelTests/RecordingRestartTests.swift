import BrigliaLink
import Foundation
import PeerCore
import XCTest

final class RecordingRestartTests: XCTestCase {
    @MainActor
    private func paired() async throws -> RecordingLab {
        let lab = try RecordingLab()
        addTeardownBlock { try await lab.cleanUp() }
        try await lab.launch(pair: true)
        return lab
    }

    @MainActor
    func testRecordingRestartDeliversQueuedVoiceOnceToOriginalComputer() async throws {
        let lab = try await paired()
        let queued = try await lab.queueWhileAway()
        await lab.terminate()
        lab.first.world.act { room, _, _ in room.relay.faults.duplicate = true }
        try await lab.launch(restoring: queued)
        try await lab.wait("original peer receipt") {
            lab.a.front.rows.first?.state == .accepted && lab.a.front.snapshot.unanswered == 0
        }
        try lab.checkDelivered(queued)

        // A further launch must read the terminal row without resubmitting it.
        await lab.terminate()
        try await lab.launch()
        try lab.checkDelivered(queued)
    }

    @MainActor
    func testRecordingRestartLostAnswerSettlesWithoutSecondDelivery() async throws {
        let lab = try await paired()
        let queued = try await lab.queueWhileAway(loseAnswer: true)
        await lab.terminate()
        try await lab.launch(restoring: queued)
        // The hello carries the peer's cumulative position. The original
        // per-item answer was lost, so the phone can only claim settlement.
        try lab.checkDelivered(queued, state: .settled)
    }

    @MainActor
    func testRecordingRestartRevokedPairingKeepsUnconfirmedNoteInOriginalArchive() async throws {
        let lab = try await paired()
        let queued = try await lab.queueWhileAway()
        await lab.terminate()
        let world = lab.first.world
        let caller = try XCTUnwrap(world.device?.key)
        XCTAssertEqual(caller.hex, queued.scope.device)
        try world.act { _, peer, now in try peer.unpair(caller, erase: false, now: now) }

        try await lab.launch(restoring: queued, revoked: true)
        XCTAssertNil(world.device)
        XCTAssertNil(lab.a.front.scope)
        XCTAssertNil(lab.store.scannerRouter?.capture(lab.first.id))
        XCTAssertFalse(try lab.a.document().paired)
        XCTAssertTrue(try lab.a.document().items.isEmpty)
        var archived = queued
        archived.state = .unknown
        XCTAssertEqual(try lab.a.rows(lab.first.id), [archived])
        XCTAssertEqual(lab.a.front.display(for: lab.first.id).kept, [archived])
        XCTAssertTrue(lab.a.stores.vault.has(scope: queued.scope, id: queued.localID))
        lab.first.checkNoDelivery()
        try lab.checkOtherChat()
    }

    @MainActor
    func testRecordingRestartDropsUnfinishedCaptureAndRejectsLateEncoder() async throws {
        let lab = try await paired()
        let old = try lab.beginAndSwitch()
        XCTAssertTrue(lab.a.front.isRecording)
        try lab.checkOtherChat()
        await lab.terminate()
        try await lab.launch()
        XCTAssertNil(lab.store.voiceOrigin)
        XCTAssertFalse(lab.a.front.isRecording)
        XCTAssertFalse(lab.store.finishRecording(lab.note, origin: old))

        // Even while the same chat is recording again, an encoder from
        // the dead front cannot finish or cancel the new recording.
        let fresh = try lab.beginAndSwitch()
        XCTAssertNotEqual(fresh.place, old.place)
        XCTAssertFalse(lab.store.finishRecording(lab.note, origin: old))
        XCTAssertEqual(lab.store.recordingOwner(fresh), lab.store.captureChat(lab.first.id))
        XCTAssertTrue(lab.a.front.isRecording)
        lab.store.cancelRecording()
        XCTAssertFalse(lab.a.front.isRecording)
        XCTAssertEqual(lab.a.front.draft, "unsent A")
        XCTAssertEqual(lab.a.recordings, [true, false])
        XCTAssertTrue(lab.a.finishes.isEmpty)
        XCTAssertEqual(try lab.a.document().nextNumber, 1)
        XCTAssertTrue(try lab.a.rows(lab.first.id).isEmpty)
        lab.first.checkNoDelivery()
        try lab.checkOtherChat()
    }

    @MainActor
    private func pairedForShare(_ mode: RecordingLab.ShareMode) async throws -> RecordingLab {
        let lab = try RecordingLab()
        addTeardownBlock { try await lab.cleanUp() }
        lab.shareMode = mode
        try await lab.launch(pair: true)
        try lab.importShare()
        return lab
    }

    @MainActor
    func testShareQueueRestartDeliversFileAndCaptionOnceWhileNamesakeIsSelected() async throws {
        let lab = try await pairedForShare(.normal)
        lab.first.world.loseSends(true)
        try lab.approveShare()
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.second.id)))
        try await lab.wait("both share items queued without a receipt") {
            lab.a.front.sendsInFlight == 0 && lab.a.front.snapshot.unanswered == 2 &&
                lab.a.front.rows.map(\.state) == [.queued, .queued]
        }
        let batch = try lab.shareRows()
        try lab.a.checkShareQueue(batch)
        lab.first.checkNoDelivery()
        try lab.checkOtherChat()

        await lab.terminate()
        lab.first.checkNoDelivery()
        lab.first.world.act { room, _, _ in room.relay.faults.duplicate = true }
        try await lab.reopenQueuedShare(batch)
        try await lab.waitForShare(batch)

        // A second reopen must have no work left for either the intake or the link.
        await lab.terminate()
        try await lab.launch()
        try lab.checkShareDelivered(batch)
    }

    @MainActor
    func testShareQueueFailedCaptionRetriesOnlyOnOriginalPairingFromNamesake() async throws {
        let lab = try await pairedForShare(.failCaptionSave)
        try lab.approveShare()
        try await lab.wait("file accepted but caption never queued") {
            lab.a.front.sendsInFlight == 0 && lab.a.front.snapshot.unanswered == 0 &&
                lab.a.front.rows.map(\.state) == [.accepted, .refused]
        }
        let batch = try lab.shareRows()
        XCTAssertEqual(batch.caption.code, ChatRow.unsent)
        let old = try XCTUnwrap(lab.store.messages.last)
        XCTAssertEqual(old.id.uuidString, batch.caption.localID)
        XCTAssertTrue(old.canRetry)
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.second.id)))
        try lab.checkOtherChat()
        await lab.terminate()
        try await lab.launch()

        // The unsent caption needs another tap. The previous front's tap
        // is stale even though the row and pairing both survived.
        lab.store.retry(old)
        XCTAssertNotNil(lab.store.notice)
        lab.store.dismissNotice()
        XCTAssertEqual(lab.a.front.sendsInFlight, 0)
        XCTAssertEqual(lab.a.front.rows, batch.rows)
        XCTAssertEqual(lab.a.front.mark(of: batch.caption), .unsent)
        XCTAssertEqual(try lab.a.rows(lab.first.id), batch.rows)
        XCTAssertEqual(try lab.a.document().nextNumber, 2)
        XCTAssertTrue(try lab.a.document().items.isEmpty)
        XCTAssertTrue(lab.first.world.texts.isEmpty)
        XCTAssertEqual(lab.first.world.act { _, peer, _ in peer.files.map(\.itemID) }, [batch.file.itemID])
        try lab.checkOtherChat()

        let target = try XCTUnwrap(lab.store.captureChat(lab.first.id))
        XCTAssertTrue(lab.store.selectChat(target))
        let retry = try XCTUnwrap(lab.store.messages.last)
        XCTAssertEqual(retry.id, old.id)
        XCTAssertEqual(retry.chatTarget, target)
        XCTAssertTrue(retry.canRetry)
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.second.id)))
        let otherDraft = lab.store.composer
        lab.store.retry(retry)
        XCTAssertEqual(lab.a.front.sendsInFlight, 1)
        XCTAssertEqual(lab.store.currentID, lab.second.id)
        XCTAssertEqual(lab.store.composer, otherDraft)
        XCTAssertNil(lab.store.localSend)
        try await lab.waitForShare(batch)
    }
}

private struct ShareBatch {
    let file: ChatRow
    let caption: ChatRow
    var rows: [ChatRow] { [file, caption] }
}

// Refuse only the first attempt to append number two. The file is already
// durable and both chat rows are in SQLite. All reads use the real slot.
private struct FailCaptionSave: PhoneLinkFiles {
    var disk: any PhoneLinkFiles
    var pending = true

    func removeAbandonedWrites() throws { try disk.removeAbandonedWrites() }
    func load(_ file: LinkFile) -> LinkStored { disk.load(file) }
    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        if pending, file == .app, LinkFileProbe.read(bytes)?.items.map(\.number) == [1, 2] {
            pending = false
            throw TestFailure.injected
        }
        try disk.save(file, bytes)
    }
}

// Each TestWorld owns one independent PeerCore main and an in-memory relay.
// The peer's files array coalesces IDs. Count every fileOutcome invocation
// as well, on the same queue as the peer.
private final class RecordingComputer {
    let world = TestWorld(clock: ManualClock())
    let keys = MemoryKeyStore()
    let directory: ComputerDirectory
    let slot: LinkSlot
    var id: String { directory.computer.hex }
    private var outcomes: [String] = []

    init(_ name: String, legacy: Bool) throws {
        let key = world.act { _, peer, _ in peer.publicKey }
        slot = legacy ? .legacy : .additional(key)
        let main = try AssistantIdentity(id: "default", generation: "first", key: key)
        directory = try ComputerDirectory(computer: key, revision: 1, name: name, reason: nil,
            entries: [.init(identity: main, character: .bree, name: "Bree", state: .free)])
        world.act { _, peer, _ in
            peer.stateSections["assistants"] = .object([.init("computer", directory.json)])
            let receive = peer.fileOutcome
            peer.fileOutcome = { [weak self] file in
                self?.outcomes.append(file.itemID)
                if file.attachedTo != nil { return receive(file) }
                return .saved(.message)
            }
        }
    }

    func checkNoDelivery() {
        world.act { _, peer, _ in
            XCTAssertTrue(outcomes.isEmpty)
            XCTAssertTrue(peer.files.isEmpty)
            XCTAssertTrue(peer.texts.isEmpty)
            XCTAssertTrue(peer.requests.allSatisfy { $0.type == .stateGet })
            XCTAssertTrue(peer.pushRegistrations.isEmpty)
        }
    }

    func loseFileAnswer() {
        // The peer handles the file and publishes its answer in the
        // same relay turn. Drop that publish after the file arrives.
        world.act { room, peer, _ in
            let take = peer.fileOutcome
            peer.fileOutcome = { file in
                room.relay.faults.loseNext = 1
                return take(file)
            }
        }
    }

    func checkReceipt(_ row: ChatRow, note: PickedFile) throws {
        try world.act { _, peer, _ in
            XCTAssertEqual(outcomes, [row.itemID])
            XCTAssertEqual(peer.files.map(\.itemID), [row.itemID])
            XCTAssertTrue(peer.texts.isEmpty)
            let file = try XCTUnwrap(peer.files.first)
            XCTAssertEqual(file.fileClass, .voice)
            XCTAssertEqual(file.name, note.name)
            XCTAssertEqual(file.description.mimeType, note.mime)
            XCTAssertNil(file.attachedTo)
            let bytes = try XCTUnwrap(BlobCipher.fromBase64(file.inline ?? ""))
            XCTAssertEqual(try BlobCipher.decrypt(bytes, description: file.description), Array(note.data))

            // ReceivedFile omits the signer. Check the actual per-device
            // receipt ledger for the single numbered inline item.
            guard case .bytes(let data) = peer.storageInUse.load(.receipts) else {
                return XCTFail("Missing peer receipts")
            }
            let receipts = try LinkJSON.parse(bytes: data, maximumBytes: 65_535)
            let devices = try XCTUnwrap(receipts.member("devices")?.arrayValue)
            XCTAssertEqual(devices.count, 1)
            let ledger = try XCTUnwrap(devices.first)
            XCTAssertEqual(ledger.member("key")?.stringValue, row.scope.device)
            XCTAssertEqual(ledger.member("pairing")?.integerValue, peer.devices.first?.pairingGeneration)
            XCTAssertEqual(ledger.member("gen")?.integerValue, row.scope.wipe)
            XCTAssertEqual(ledger.member("admitted")?.integerValue, 1)
            XCTAssertEqual(ledger.member("accepted")?.integerValue, 1)
        }
    }
}

@MainActor
private final class RecordingLab {
    // Put the recording in the key-bound slot. The original slot opens
    // first, so B is already selected before A can resume on each launch.
    let first: RecordingComputer
    let second: RecordingComputer
    let note = PickedFile(data: Data([1, 3, 5, 7]), name: "note.ogg", mime: "audio/ogg", kind: .voice)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let hop = ManualHop()
    private var original: [LinkSlot: AssistantTarget] = [:]
    private var links: [LinkSlot: RecordingLink] = [:]
    enum ShareMode { case normal, failCaptionSave }
    var shareMode: ShareMode?
    private lazy var shareDefaults = ShareQueueDefaults(suiteName: UUID().uuidString)
    private var reopeningShare: ShareBatch?
    private(set) var store: AppStore!
    var a: RecordingLink { links[first.slot]! }
    private var b: RecordingLink { links[second.slot]! }
    private var otherDraft = ComposerState()

    init() throws {
        first = try RecordingComputer("Computer A", legacy: false)
        second = try RecordingComputer("Computer B", legacy: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func wait(_ event: String, until done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        repeat {
            hop.run()
            if done() { return }
            await Task.yield()
        } while clock.now < deadline
        XCTFail("Timed out waiting for \(event)")
        throw TestFailure.injected
    }

    func launch(pair: Bool = false, restoring queued: ChatRow? = nil, revoked: Bool = false) async throws {
        let computers = [second, first]
        let factory = LinkSlotFactory(support: root, keyStore: { account in
            guard let computer = computers.first(where: { $0.slot.account == account }) else {
                XCTFail("Unexpected key store")
                return MemoryKeyStore()
            }
            return computer.keys
        })
        if pair {
            XCTAssertEqual(try factory.slots(), [.legacy])
            XCTAssertEqual(try factory.reserve(for: first.directory.computer), first.slot)
        }
        XCTAssertEqual(try factory.slots(), computers.map(\.slot))
        var opened: [LinkSlot] = []
        let routes = AssistantLinkRouter.Factory(slots: { try factory.slots() }, open: { [unowned self] slot in
            let computer = try XCTUnwrap(computers.first { $0.slot == slot })
            var stores = try factory.open(slot)
            if pair && shareMode == .failCaptionSave && computer === first {
                stores.storage = FailCaptionSave(disk: stores.storage)
            }
            let link = RecordingLink(stores, world: computer.world, hop: hop)
            link.shareActions = shareMode != nil
            links[slot] = link
            opened.append(slot)
            return .init(link: link)
        }, association: { _ in throw TestFailure.injected }, reserve: { _ in throw TestFailure.injected })
        let router = AssistantLinkRouter(factory: routes, now: { [first] in first.world.clock.current.seconds },
                                         schedule: { $0() })
        guard opened == computers.map(\.slot) else {
            XCTFail("Router failed to open both registered slots in order")
            throw TestFailure.injected
        }
        let defaults = try XCTUnwrap(RecordingDefaults(suiteName: UUID().uuidString))
        store = AppStore(link: router, isLive: true, updateDefaults: defaults)
        for computer in computers {
            let link = try XCTUnwrap(links[computer.slot])
            let front = link.front
            if let batch = reopeningShare, computer === first {
                XCTAssertEqual(store.currentID, second.id)
                try link.checkShareQueue(batch)
            }
            if let queued, computer === first {
                // Inspect both newly opened stores before the replacement
                // host gets a chance to process even its first hello.
                XCTAssertEqual(try link.rows(computer.id), [queued])
                XCTAssertEqual(try link.document().items.map(\.itemID), [queued.itemID])
            }
            await front.host.start()
            if let batch = reopeningShare, computer === first {
                while !front.hasReported && hop.count > 0 { hop.take(0)() }
                XCTAssertEqual(front.rows, batch.rows)
                XCTAssertEqual(front.snapshot.unanswered, 2)
                XCTAssertEqual(store.currentID, second.id)
            }
            if let queued, computer === first {
                // start() publishes the restored book synchronously. Take
                // just that report even if the relay already answered.
                while !front.hasReported && hop.count > 0 { hop.take(0)() }
                XCTAssertEqual(front.rows, [queued])
                XCTAssertEqual(front.snapshot.unanswered, 1)
                XCTAssertEqual(store.currentID, second.id)
            }
            if pair {
                let caller = try await front.host.pair(payload: computer.world.offer())
                XCTAssertEqual(caller, computer.keys.current?.publicKey.hex)
            }
            if revoked && computer === first {
                try await wait("revocation and archived row") {
                    front.snapshot.phase == .unpaired && front.shelf?.rows.count == 1
                }
                continue
            }
            try await wait("authenticated main and directory on \(computer.directory.name)") {
                front.snapshot.reconciled && front.remote?.operations.directory == computer.directory &&
                    front.remote?.operations.refreshing == false
            }
            let target = try XCTUnwrap(store.captureChat(computer.id))
            let scope = try XCTUnwrap(front.scope)
            let device = try XCTUnwrap(computer.world.device)
            XCTAssertEqual(computer.keys.saves, 1)
            XCTAssertEqual(computer.keys.current?.publicKey, device.key)
            XCTAssertEqual(scope.assistant, computer.id)
            XCTAssertEqual(scope.device, device.key.hex)
            XCTAssertEqual(front.remote?.operations.access?.owner.scope, scope)
            XCTAssertEqual(front.remote?.operations.access?.owner.pairing, device.pairingGeneration)
            XCTAssertEqual(target.pairing, scope.device)
            XCTAssertEqual(target.chat, ChatFront.identity(scope))
            let route = try XCTUnwrap(router.capture(computer.id))
            XCTAssertTrue(router.activeLink(for: route) === link)
            if pair {
                original[computer.slot] = target
            } else {
                let old = try XCTUnwrap(original[computer.slot])
                XCTAssertEqual(target.assistant, old.assistant)
                XCTAssertEqual(target.pairing, old.pairing)
                XCTAssertEqual(target.chat, old.chat)
                XCTAssertNotEqual(target.place, old.place)
                XCTAssertFalse(store.selectChat(old))
            }
            if computer === second {
                XCTAssertTrue(store.selectChat(target))
                // Composer contents are front-local. A fresh draft on B
                // must also survive A's automatic recovery and receipt.
                let text = pair ? "unsent B" : "new draft B"
                let file = PickedFile(data: Data([42]), name: "keep.bin", mime: "application/octet-stream", kind: .file)
                store.composerText = text
                store.attach(file)
                otherDraft = ComposerState(text: text, files: [ComposerFile(picked: file)])
                XCTAssertEqual(store.composer, otherDraft)
            }
        }
        XCTAssertTrue(store.stateKnown)
        if !revoked {
            XCTAssertEqual(store.assistants.map(\.id), computers.map(\.id))
            XCTAssertEqual(store.assistants.map(\.name), ["Bree", "Bree"])
            XCTAssertNotEqual(first.id, second.id)
            XCTAssertNotEqual(a.front.scope?.device, b.front.scope?.device)
        }
        try checkOtherChat()
    }

    func terminate() async {
        for link in links.values {
            let stopped = await link.front.host.stopForReopen()
            XCTAssertTrue(stopped)
            if !stopped { await link.front.host.stop() }
        }
        hop.run()
        XCTAssertNil(store?.voiceOrigin)
        for link in links.values {
            XCTAssertTrue(link.front.ended)
            XCTAssertNil(link.front.keptComposing)
        }
        store = nil
        links.removeAll()
        for computer in [first, second] {
            computer.world.settle()
            XCTAssertEqual(computer.world.connections, 0)
            computer.world.loseSends(false)
            computer.world.clock.advance(seconds: 6)
        }
    }

    func cleanUp() async throws {
        await terminate()
        for computer in [first, second] { computer.world.act { _, peer, _ in peer.stop() } }
        try FileManager.default.removeItem(at: root)
    }

    func beginAndSwitch() throws -> AppStore.VoiceOrigin {
        let target = try XCTUnwrap(store.captureChat(first.id))
        XCTAssertTrue(store.selectChat(target))
        store.composerText = "unsent A"
        let origin = store.beginRecording()
        store.isRecording = true
        XCTAssertTrue(store.selectChat(store.captureChat(second.id)))
        XCTAssertEqual(store.recordingOwner(origin), target)
        return origin
    }

    func queueWhileAway(loseAnswer: Bool = false) async throws -> ChatRow {
        let origin = try beginAndSwitch()
        let wrong = AppStore.VoiceOrigin(place: store.composerPlace, id: origin.id)
        XCTAssertFalse(store.finishRecording(note, origin: wrong))
        XCTAssertTrue(a.front.isRecording)
        XCTAssertTrue(a.finishes.isEmpty)
        XCTAssertEqual(a.front.draft, "unsent A")
        try checkOtherChat()

        if loseAnswer {
            first.loseFileAnswer()
        } else {
            first.world.loseSends(true)
        }
        XCTAssertTrue(store.finishRecording(note, origin: origin))
        // A local .draft or the callback returning true is insufficient
        // evidence of a restartable send.
        try await wait("one numbered voice item saved before confirmation") {
            self.a.front.sendsInFlight == 0 && self.a.front.snapshot.unanswered == 1 &&
                self.a.front.rows.first?.state == .queued &&
                (!loseAnswer || self.first.world.act { _, peer, _ in !peer.files.isEmpty })
        }
        let row = try XCTUnwrap(a.front.rows.first)
        XCTAssertEqual(a.finishes, [first.id])
        XCTAssertEqual(a.recordings, [true])
        XCTAssertEqual(a.front.draft, "unsent A")
        XCTAssertFalse(a.front.isRecording)
        XCTAssertEqual(row.scope, a.front.scope)
        XCTAssertEqual(row.direction, .outgoing)
        XCTAssertEqual(row.kind, .file)
        XCTAssertEqual(FileInfo.decoded(row.text), FileInfo(name: note.name, mime: note.mime,
                                                           kind: "voice", size: Int64(note.data.count)))
        XCTAssertEqual(try a.rows(first.id), [row])
        let file = try a.document()
        XCTAssertTrue(file.paired)
        XCTAssertEqual(file.assistant, first.id)
        XCTAssertEqual(file.generation, row.scope.wipe)
        XCTAssertEqual(file.items.map(\.itemID), [row.itemID])
        XCTAssertEqual(file.items.map(\.number), [1])
        XCTAssertEqual(file.nextNumber, 2)
        if loseAnswer {
            XCTAssertEqual(first.world.act { room, _, _ in room.relay.faults.loseNext }, 0)
            try first.checkReceipt(row, note: note)
        } else {
            first.checkNoDelivery()
        }
        try checkOtherChat()
        return row
    }

    func checkOtherChat() throws {
        XCTAssertEqual(store.currentID, second.id)
        XCTAssertEqual(store.composer, otherDraft)
        XCTAssertEqual(b.front.draftFiles.map(\.bytes), [[42]])
        XCTAssertNil(store.localSend)
        XCTAssertNil(store.notice)
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertTrue(b.finishes.isEmpty)
        XCTAssertTrue(b.recordings.isEmpty)
        XCTAssertEqual(b.front.sendsInFlight, 0)
        XCTAssertEqual(b.front.snapshot.unanswered, 0)
        XCTAssertEqual(b.front.heldCount, 0)
        XCTAssertTrue(b.front.rows.isEmpty)
        XCTAssertTrue(try b.rows(first.id).isEmpty)
        XCTAssertTrue(try b.rows(second.id).isEmpty)
        XCTAssertTrue(try a.rows(second.id).isEmpty)
        let file = try b.document()
        XCTAssertEqual(file.assistant, second.id)
        XCTAssertTrue(file.paired)
        XCTAssertTrue(file.items.isEmpty)
        XCTAssertEqual(file.nextNumber, 1)
        second.checkNoDelivery()
    }

    func checkDelivered(_ queued: ChatRow, state: ChatRow.State = .accepted) throws {
        try checkOtherChat()
        var terminal = queued
        terminal.state = state
        XCTAssertEqual(a.front.rows, [terminal])
        XCTAssertEqual(try a.rows(first.id), [terminal])
        XCTAssertEqual(a.front.scope, queued.scope)
        XCTAssertTrue(a.finishes.isEmpty)
        XCTAssertTrue(a.recordings.isEmpty)
        let file = try a.document()
        XCTAssertTrue(file.items.isEmpty)
        XCTAssertEqual(file.nextNumber, 2)
        let url = try XCTUnwrap(a.stores.vault.url(scope: queued.scope, id: queued.localID))
        XCTAssertEqual(try Data(contentsOf: url), note.data)
        XCTAssertFalse(b.stores.vault.has(scope: queued.scope, id: queued.localID))
        try first.checkReceipt(queued, note: note)
        let target = try XCTUnwrap(store.captureChat(first.id))
        XCTAssertTrue(store.selectChat(target))
        XCTAssertEqual(store.messages.map(\.id.uuidString), [queued.localID])
        let message = try XCTUnwrap(store.messages.first)
        XCTAssertEqual(message.chatTarget, target)
        XCTAssertEqual(message.sender, .user)
        XCTAssertFalse(message.canRetry)
        store.retry(message)
        XCTAssertNotNil(store.notice)
        store.dismissNotice()
        XCTAssertTrue(store.selectChat(store.captureChat(second.id)))
        try checkOtherChat()
    }
}

private enum ShareSample {
    static let data = Data("inline sample for A".utf8)
    static let name = "sample.txt"
    static let mime = "text/plain"
    static let caption = "Read the attached sample"
}

private final class ShareQueueDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}

private extension RecordingLab {
    // Keep the process-wide journal override entirely within one main-actor turn.
    func withShareIntake(_ body: (URL) throws -> Void) throws {
        let defaults = try XCTUnwrap(shareDefaults)
        let previous = ShareIntake.owedDefaults
        ShareIntake.owedDefaults = defaults
        ShareIntake.forgetSeenDeletionsForTesting()
        defer {
            ShareIntake.forgetSeenDeletionsForTesting()
            ShareIntake.owedDefaults = previous
        }
        try body(root.appendingPathComponent("share", isDirectory: true))
    }

    func importShare() throws {
        try withShareIntake { folder in
            try checkOtherChat()
            XCTAssertTrue(ShareIntake.publishTargets(store: store, root: folder))
            guard case .value(let list) = SharedStaging.offeredTargets(root: folder) else {
                XCTFail("No verified share targets")
                throw TestFailure.injected
            }
            let chooser = try XCTUnwrap(SharedStaging.Chooser(list, unnamed: "Connection"))
            XCTAssertNil(chooser.automatic)
            XCTAssertEqual(chooser.choices.map(\.name), ["Bree", "Bree"])
            let choice = try XCTUnwrap(chooser.choices.first { $0.computer == first.directory.name })
            var draft = try SharedStaging.begin(root: folder)
            try draft.add(data: ShareSample.data, name: ShareSample.name, kind: .file, type: "public.plain-text")
            draft.texts = [ShareSample.caption]
            XCTAssertTrue(try chooser.commit(draft, selection: choice))

            XCTAssertEqual(ShareIntake.takeIn(store: store, root: folder), .init())
            let entry = try XCTUnwrap(SharedStaging.entries(root: folder).first?.entry)
            let target = try XCTUnwrap(list.targets.first { $0.assistant == first.id })
            XCTAssertEqual(entry.assistant, first.id)
            XCTAssertEqual(entry.token, target.token)
            XCTAssertNotNil(entry.binding)
            XCTAssertEqual(entry.binding, target.binding)
            XCTAssertNotNil(entry.chatDigest)
            XCTAssertTrue(entry.matches(chatKey: try XCTUnwrap(store.chatKey(of: first.id)), target: target))
            XCTAssertEqual(a.composer(for: first.id), ComposerState())
            try checkOtherChat()

            // Coming back, the app opens the chat it was shared to, unless
            // the user chose a chat after sharing.
            XCTAssertNil(ShareIntake.waitingChat(store: store, root: folder, now: Date().addingTimeInterval(3600)))
            XCTAssertEqual(ShareIntake.waitingChat(store: store, root: folder), store.captureChat(first.id))
            XCTAssertTrue(store.selectChat(store.captureChat(first.id)))
            XCTAssertNil(ShareIntake.waitingChat(store: store, root: folder))
            XCTAssertEqual(ShareIntake.takeIn(store: store, root: folder), .init(files: 1, texts: 1))
            XCTAssertTrue(SharedStaging.entries(root: folder).isEmpty)
            XCTAssertEqual(ShareIntake.takeIn(store: store, root: folder), .init())
            XCTAssertEqual(store.composerText, ShareSample.caption)
            XCTAssertEqual(store.composerFiles.map(\.name), [ShareSample.name])
            XCTAssertEqual(a.front.draftFiles.map(\.bytes), [Array(ShareSample.data)])
            XCTAssertNil(store.localSend)
            XCTAssertTrue(store.messages.isEmpty)
            XCTAssertEqual(a.front.sendsInFlight, 0)
            XCTAssertTrue(try a.rows(first.id).isEmpty)
            XCTAssertTrue(try a.document().items.isEmpty)
            XCTAssertEqual(try a.document().nextNumber, 1)
            first.checkNoDelivery()
        }
    }

    func approveShare() throws {
        let target = try XCTUnwrap(store.captureChat(first.id))
        XCTAssertEqual(store.target, target)
        XCTAssertTrue(store.sendComposed(for: target, expected: store.composer))
        XCTAssertEqual(store.localSend?.place, target.place)
        XCTAssertEqual(store.composer, ComposerState())
    }

    func shareRows() throws -> ShareBatch {
        let rows = a.front.rows
        XCTAssertEqual(rows.map(\.kind), [.file, .text])
        let batch = ShareBatch(file: try XCTUnwrap(rows.first), caption: try XCTUnwrap(rows.last))
        let scope = try XCTUnwrap(a.front.scope)
        XCTAssertEqual(rows.map(\.scope), [scope, scope])
        XCTAssertEqual(rows.map(\.direction), [.outgoing, .outgoing])
        XCTAssertNotEqual(batch.file.itemID, batch.caption.itemID)
        XCTAssertNotEqual(batch.file.localID, batch.caption.localID)
        XCTAssertEqual(batch.caption.text, ShareSample.caption)
        XCTAssertEqual(FileInfo.decoded(batch.file.text),
                       FileInfo(name: ShareSample.name, mime: ShareSample.mime, kind: "file",
                                size: Int64(ShareSample.data.count), of: batch.caption.itemID))
        XCTAssertEqual(try a.rows(first.id), rows)
        return batch
    }

    func reopenQueuedShare(_ batch: ShareBatch) async throws {
        reopeningShare = batch
        defer { reopeningShare = nil }
        try await launch()
    }

    func waitForShare(_ batch: ShareBatch) async throws {
        try await wait("file and caption accepted on A") {
            self.a.front.sendsInFlight == 0 && self.a.front.snapshot.unanswered == 0 &&
                self.a.front.rows.map(\.state) == [.accepted, .accepted]
        }
        try checkShareDelivered(batch)
    }

    func checkShareDelivered(_ batch: ShareBatch) throws {
        try checkOtherChat()
        let terminal = batch.rows.map { row -> ChatRow in
            var result = row
            result.state = .accepted
            result.code = nil
            return result
        }
        XCTAssertEqual(a.front.scope, batch.file.scope)
        XCTAssertEqual(a.front.rows, terminal)
        XCTAssertEqual(try a.rows(first.id), terminal)
        XCTAssertTrue(try a.document().items.isEmpty)
        XCTAssertEqual(try a.document().nextNumber, 3)
        let url = try XCTUnwrap(a.stores.vault.url(scope: batch.file.scope, id: batch.file.localID))
        XCTAssertEqual(try Data(contentsOf: url), ShareSample.data)
        XCTAssertFalse(b.stores.vault.has(scope: batch.file.scope, id: batch.file.localID))
        XCTAssertFalse(b.stores.vault.has(scope: try XCTUnwrap(b.front.scope), id: batch.file.localID))
        try first.checkShareReceipt(batch)
        try withShareIntake { folder in
            let original = try XCTUnwrap(SharedStaging.readTargets(root: folder))
            let target = try XCTUnwrap(store.captureChat(first.id))
            XCTAssertTrue(store.selectChat(target))
            XCTAssertTrue(ShareIntake.publishTargets(store: store, root: folder))
            XCTAssertEqual(SharedStaging.readTargets(root: folder), original)
            XCTAssertEqual(ShareIntake.takeIn(store: store, root: folder), .init())
            XCTAssertEqual(store.composer, ComposerState())
            XCTAssertEqual(store.messages.map(\.id.uuidString), terminal.map(\.localID))
            XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == target && $0.sender == .user })
            XCTAssertTrue(store.selectChat(store.captureChat(second.id)))
        }
        try checkOtherChat()
    }
}

private extension RecordingComputer {
    func checkShareReceipt(_ batch: ShareBatch) throws {
        try world.act { _, peer, _ in
            XCTAssertEqual(outcomes, [batch.file.itemID])
            XCTAssertEqual(peer.files.map(\.itemID), [batch.file.itemID])
            XCTAssertEqual(peer.textIDs, [batch.caption.itemID])
            XCTAssertEqual(peer.texts, [ShareSample.caption])
            XCTAssertEqual(Array(peer.carriers.values), [ShareSample.caption])
            let file = try XCTUnwrap(peer.files.first)
            XCTAssertEqual(file.attachedTo, batch.caption.itemID)
            XCTAssertEqual(file.fileClass, .file)
            XCTAssertEqual(file.name, ShareSample.name)
            XCTAssertEqual(file.description.mimeType, ShareSample.mime)
            let bytes = try XCTUnwrap(BlobCipher.fromBase64(file.inline ?? ""))
            XCTAssertEqual(try BlobCipher.decrypt(bytes, description: file.description), Array(ShareSample.data))

            guard case .bytes(let data) = peer.storageInUse.load(.receipts) else {
                return XCTFail("Missing share receipts")
            }
            let receipts = try LinkJSON.parse(bytes: data, maximumBytes: 65_535)
            let devices = try XCTUnwrap(receipts.member("devices")?.arrayValue)
            XCTAssertEqual(devices.count, 1)
            let ledger = try XCTUnwrap(devices.first)
            XCTAssertEqual(ledger.member("key")?.stringValue, batch.file.scope.device)
            XCTAssertEqual(ledger.member("pairing")?.integerValue, peer.devices.first?.pairingGeneration)
            XCTAssertEqual(ledger.member("gen")?.integerValue, batch.file.scope.wipe)
            XCTAssertEqual(ledger.member("admitted")?.integerValue, 2)
            XCTAssertEqual(ledger.member("accepted")?.integerValue, 2)
        }
    }
}

private final class RecordingDefaults: UserDefaults {
    override func data(forKey key: String) -> Data? { nil }
    override func stringArray(forKey key: String) -> [String]? { nil }
    override func object(forKey key: String) -> Any? { nil }
    override func set(_ value: Any?, forKey key: String) {}
}

// DiskFileVault.erase also sweeps the shared viewer cache. No test here
// requests a wipe, even when removing the phone. Fail closed on any erase.
private final class RecordingVault: FileVault {
    let disk: DiskFileVault
    init(_ disk: DiskFileVault) { self.disk = disk }
    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws { try disk.keep(bytes, scope: scope, id: id) }
    func url(scope: ChatScope, id: String) -> URL? { disk.url(scope: scope, id: id) }
    func has(scope: ChatScope, id: String) -> Bool { disk.has(scope: scope, id: id) }
    func settle(scope: ChatScope, id: String) throws { try disk.settle(scope: scope, id: id) }
    func erase(assistant: String, before: Int64?) throws {
        XCTFail("Unexpected file erase")
        throw TestFailure.injected
    }
}

// The model target excludes LiveLink. Only translate the model calls and
// front reports here. No test-owned queue, retry, or restored chat state.
private final class RecordingLink: AssistantLink {
    let stores: LinkStores
    let front: ChatFront
    var shareActions = false
    var onChange: (() -> Void)?
    private(set) var recordings: [Bool] = []
    private(set) var finishes: [String] = []

    init(_ stores: LinkStores, world: TestWorld, hop: ManualHop) {
        self.stores = stores
        var config = PhoneHost.Configuration()
        config.slot = stores.slot
        config.runsTicker = false
        config.assistantDiscovery = true
        config.files = FileConfiguration(blossom: BlossomClient(endpoint: { _ in nil }), hosts: [],
                                         vault: RecordingVault(stores.vault), ledger: stores.ledger)
        front = ChatFront(hop: { hop.add($0) }) { report in
            PhoneHost(keys: stores.keys, storage: stores.storage, chat: stores.chat, factory: world.factory,
                      clock: world.clock, configuration: config, report: report)
        }
        front.onChange = { [weak self] in self?.onChange?() }
    }

    func document() throws -> LinkFileProbe.Contents {
        guard case .bytes(let bytes) = stores.storage.load(.app) else { throw TestFailure.injected }
        return try XCTUnwrap(LinkFileProbe.read(bytes))
    }

    func rows(_ id: String) throws -> [ChatRow] {
        guard case .value(let rows) = stores.chat.rows(of: id) else { throw TestFailure.injected }
        return rows
    }

    func assistantOperations(for id: String) -> AssistantDesk.Report? {
        guard shareActions, id == front.scope?.assistant else { return nil }
        return front.remote?.operations
    }

    func checkShareQueue(_ batch: ShareBatch) throws {
        XCTAssertEqual(try rows(batch.file.scope.assistant), batch.rows)
        let queue = try document()
        XCTAssertTrue(queue.paired)
        XCTAssertEqual(queue.assistant, batch.file.scope.assistant)
        XCTAssertEqual(queue.generation, batch.file.scope.wipe)
        XCTAssertEqual(queue.items.map(\.number), [1, 2])
        XCTAssertEqual(queue.items.map(\.itemID), batch.rows.map(\.itemID))
        XCTAssertEqual(queue.nextNumber, 3)
    }

    var stateKnown: Bool { front.hasReported && !front.ended && !front.snapshot.indeterminate }
    var assistants: [Assistant] {
        guard stateKnown, let scope = front.scope, front.snapshot.phase == .paired else { return [] }
        return [Assistant(id: scope.assistant, name: front.snapshot.assistantName,
                          computer: front.remote?.operations.directory?.name ?? "", version: "",
                          state: front.snapshot.reconciled ? .idle : .connecting,
                          unread: 0, preview: "", accent: .sage)]
    }
    func pairingID(for id: String) -> String? { front.pairing(with: id) }
    func chatID(for id: String) -> String? { pairingID(for: id) == nil ? nil : front.chatIdentity }
    func composerGeneration(for id: String) -> Int { front.deletions(of: id) }
    func markRead(assistantID: String) { XCTAssertEqual(assistantID, front.scope?.assistant) }

    func messages(for id: String) -> [ChatMessage] {
        front.display(for: id).live.compactMap { row in
            guard let uuid = UUID(uuidString: row.localID) else { XCTFail("Invalid row ID"); return nil }
            return ChatMessage(id: uuid, row.direction == .outgoing ? .user : .assistant,
                               at: Date(timeIntervalSince1970: Double(row.sentAt) / 1000), row.text,
                               canRetry: row.kind == .text)
        }
    }

    func composer(for id: String) -> ComposerState {
        guard pairingID(for: id) != nil else { return ComposerState() }
        let files = front.draftFiles.map {
            ComposerFile(id: $0.id, name: $0.name, kind: $0.fileClass == .voice ? .voice : .file, size: $0.bytes.count)
        }
        return ComposerState(text: front.draft, recording: front.isRecording, files: files,
                             fullQuality: front.draftFullQuality)
    }
    func compose(_ text: String, for id: String) {
        XCTAssertEqual(id, front.scope?.assistant)
        front.compose(text)
    }
    func attach(_ file: PickedFile, for id: String) {
        XCTAssertEqual(id, front.scope?.assistant)
        front.attach(Self.outgoing(file))
    }
    func record(_ on: Bool, for id: String) {
        XCTAssertEqual(id, front.scope?.assistant)
        recordings.append(on)
        front.record(on)
    }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {
        finishes.append(id)
        XCTAssertEqual(id, front.scope?.assistant)
        XCTAssertTrue(front.finishRecording(audio.map(Self.outgoing), compressTooLarge: compressTooLarge,
                                            voiceOnly: voiceOnly))
    }
    private static func outgoing(_ file: PickedFile) -> OutgoingFile {
        OutgoingFile(id: file.id, bytes: Array(file.data), name: file.name, mime: file.mime,
                     fileClass: file.kind == .voice ? .voice : .file, dimensions: file.dimensions)
    }
}

// No other model action should be needed to recover an accepted item.
extension RecordingLink {
    var notice: String? { nil }
    var pairing: PairingWait? { nil }
    var pairingRemoved: String? { nil }
    func remote(for id: String) -> RemoteView? { nil }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func retry(_ messageID: UUID, assistantID: String) {
        guard shareActions else { return XCTFail("Unexpected retry") }
        XCTAssertEqual(assistantID, front.scope?.assistant)
        front.retry(messageID)
    }
    func send(_ draft: Draft, to id: String) { XCTFail() }
    func sendComposed(to id: String, compressTooLarge: Bool) {
        guard shareActions else { return XCTFail() }
        XCTAssertEqual(id, front.scope?.assistant)
        front.sendDraft(compressTooLarge: compressTooLarge)
    }
    func detach(_ fileID: UUID, for id: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) { XCTFail() }
    func stop(assistantID: String) { XCTFail() }
    func perform(_ action: AssistantAction, assistantID: String) { XCTFail() }
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail() }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { XCTFail(); return URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { XCTFail() }
    func cancelPairing() { XCTFail() }
    func dismissPairingRemoved() { XCTFail() }
    func forget(assistantID: String, pairing: String?) { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func dismissNotice() { XCTFail() }
}

// Both slots use this one test-local vault so an erase under the wrong key
// is observable. No viewer URLs, temporary copies or shared cache cleanup.
private final class FarewellVault: FileVault, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [ChatScope: [String: [UInt8]]] = [:]
    private var attempts: [String] = []
    private var failFirst: Bool

    init(failFirst: Bool) { self.failFirst = failFirst }

    var erases: [String] { lock.withLock { attempts } }
    func bytes(_ row: ChatRow) -> [UInt8]? { lock.withLock { contents[row.scope]?[row.localID] } }
    func url(scope: ChatScope, id: String) -> URL? { nil }
    func has(scope: ChatScope, id: String) -> Bool { lock.withLock { contents[scope]?[id] != nil } }
    func settle(scope: ChatScope, id: String) throws {
        guard has(scope: scope, id: id) else { throw TestFailure.injected }
    }

    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws {
        lock.withLock {
            if contents[scope]?[id] == nil { contents[scope, default: [:]][id] = bytes }
        }
    }

    func erase(assistant: String, before: Int64?) throws {
        try lock.withLock {
            attempts.append(assistant)
            guard before == nil else {
                XCTFail("Expected a complete assistant erase")
                throw TestFailure.injected
            }
            if failFirst {
                failFirst = false
                throw TestFailure.injected
            }
            contents = contents.filter { $0.key.assistant != assistant }
        }
    }
}

@MainActor
private final class FarewellLink {
    let computer: RecordingComputer
    let vault: FarewellVault
    let factory: LinkSlotFactory
    let hop = ManualHop()
    var world: TestWorld { computer.world }
    private(set) var stores: LinkStores!
    private(set) var front: ChatFront!

    init(_ computer: RecordingComputer, factory: LinkSlotFactory, vault: FarewellVault) {
        self.computer = computer
        self.factory = factory
        self.vault = vault
    }

    func stop() async {
        if let front {
            let stopped = await front.host.stopForReopen()
            XCTAssertTrue(stopped)
            if !stopped { await front.host.stop() }
            hop.run()
        }
        front = nil
        stores = nil
        world.settle()
        XCTAssertEqual(world.connections, 0)
    }

    // Open new link and SQLite readers before letting the host run recovery.
    func reopen() async throws {
        await stop()
        let opened = try factory.open(computer.slot)
        stores = opened
        var config = PhoneHost.Configuration()
        config.slot = opened.slot
        config.runsTicker = false
        config.assistantDiscovery = true
        config.files = FileConfiguration(blossom: BlossomClient(endpoint: { _ in nil }), hosts: [], vault: vault)
        front = ChatFront(hop: { [hop] in hop.add($0) }) { report in
            PhoneHost(keys: opened.keys, storage: opened.storage, chat: opened.chat, factory: world.factory,
                      clock: world.clock, configuration: config, report: report)
        }
    }

    func wait(_ event: String, until done: (ChatFront) -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        repeat {
            hop.run()
            if done(front) { return }
            await Task.yield()
        } while clock.now < deadline
        XCTFail("Timed out waiting for \(event)")
        throw TestFailure.injected
    }

    func pair() async throws -> ChatScope {
        try await reopen()
        await front.host.start()
        let device = try await front.host.pair(payload: world.offer())
        try await wait("paired session and directory") {
            $0.snapshot.reconciled && $0.remote?.operations.directory == computer.directory &&
                $0.remote?.operations.refreshing == false && $0.snapshot.waitingPublishes == 0
        }
        let scope = try XCTUnwrap(front.scope)
        XCTAssertEqual(scope.assistant, computer.id)
        XCTAssertEqual(scope.device, device)
        XCTAssertEqual(world.device?.key.hex, device)
        XCTAssertEqual(front.snapshot.assistantName, "Bree")
        return scope
    }

    func document() throws -> LinkFileProbe.Contents {
        guard case .bytes(let bytes) = stores.storage.load(.app) else { throw TestFailure.injected }
        return try XCTUnwrap(LinkFileProbe.read(bytes))
    }

    func rows() throws -> [ChatRow] {
        guard case .value(let rows) = stores.chat.rows(of: computer.id) else { throw TestFailure.injected }
        return rows
    }

    func sendFile(_ bytes: [UInt8], scope: ChatScope, expecting state: ChatRow.State) async throws -> ChatRow {
        let file = OutgoingFile(bytes: bytes, name: "sample.bin", mime: "application/octet-stream", fileClass: .file)
        let ids = try await front.host.sendFiles([file], caption: nil, scope: scope)
        try await wait("file \(state)") { $0.rows.last?.localID == ids.first && $0.rows.last?.state == state }
        let row = try XCTUnwrap(front.rows.last)
        XCTAssertEqual(row.scope, scope)
        XCTAssertEqual(vault.bytes(row), bytes)
        return row
    }

    func queueOffline(_ scope: ChatScope) async throws -> ChatRow {
        world.setOffline(true)
        world.dropConnections()
        try await wait("no relay") { $0.snapshot.relaysUp == 0 && !$0.snapshot.reconciled }
        let file = try await sendFile([1, 2, 3], scope: scope, expecting: .queued)
        XCTAssertEqual(front.mark(of: file), .waiting)
        let history = front.rows
        let pending = history.filter { $0.state == .queued }
        XCTAssertEqual(front.snapshot.unanswered, pending.count)
        try await reopen()
        XCTAssertEqual(try rows(), history)
        let saved = try document()
        XCTAssertTrue(saved.paired)
        XCTAssertEqual(saved.assistant, scope.assistant)
        XCTAssertEqual(saved.items.map(\.itemID), pending.map(\.itemID))
        XCTAssertEqual(saved.items.map(\.number), pending.indices.map { Int64($0 + 1) })
        XCTAssertTrue(saved.duties.isEmpty)
        XCTAssertTrue(vault.erases.isEmpty)
        computer.checkNoDelivery()
        return file
    }

    func startWithQueue(_ file: ChatRow) async throws {
        let history = try rows()
        await front.host.start()
        // Inspect the synchronous startup report before any relay responses.
        while !front.hasReported && hop.count > 0 { hop.take(0)() }
        XCTAssertEqual(front.scope, file.scope)
        XCTAssertEqual(front.rows, history)
        XCTAssertEqual(front.rows.last, file)
        XCTAssertEqual(front.snapshot.unanswered, history.filter { $0.state == .queued }.count)
    }

    func checkRemoved(_ file: ChatRow, pending: Bool = false) async throws {
        try await wait("computer removal") { $0.snapshot.phase == .unpaired }
        XCTAssertFalse(front.snapshot.indeterminate)
        XCTAssertFalse(front.snapshot.reconciled)
        // The original device key is still present, but has no pairing.
        XCTAssertEqual(front.snapshot.device, file.scope.device)
        XCTAssertNil(front.snapshot.assistant)
        XCTAssertNil(front.scope)
        XCTAssertEqual(front.snapshot.mustErase, pending)
        XCTAssertEqual(front.snapshot.unanswered, 0)
        XCTAssertTrue(front.snapshot.known.isEmpty)
        XCTAssertNil(front.shelf)
        XCTAssertTrue(front.rows.isEmpty)
        do {
            try await front.host.say("stale send", scope: file.scope)
            XCTFail("Accepted the old device scope")
        } catch PhoneHost.Refusal.notReady {}
        let saved = try document()
        XCTAssertFalse(saved.paired)
        XCTAssertNil(saved.assistant)
        XCTAssertTrue(saved.items.isEmpty)
        XCTAssertEqual(saved.duties, pending ? [computer.id] : [])
        XCTAssertTrue(try rows().isEmpty)
        XCTAssertEqual(vault.bytes(file), pending ? [1, 2, 3] : nil)
        XCTAssertNil(world.device)
        computer.checkNoDelivery()
    }
}

extension RecordingRestartTests {
    @MainActor
    private func farewellLinks(failFirst: Bool = false) throws -> (FarewellLink, FarewellLink) {
        let a = try RecordingComputer("Office", legacy: false)
        let b = try RecordingComputer("Office", legacy: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let factory = LinkSlotFactory(support: root, keyStore: { account in
            if account == a.slot.account { return a.keys }
            if account == b.slot.account { return b.keys }
            XCTFail("Unexpected key store")
            return MemoryKeyStore()
        })
        let vault = FarewellVault(failFirst: failFirst)
        let first = FarewellLink(a, factory: factory, vault: vault)
        let second = FarewellLink(b, factory: factory, vault: vault)
        addTeardownBlock {
            for link in [first, second] {
                await link.stop()
                await link.world.act { _, peer, _ in peer.stop() }
            }
            try FileManager.default.removeItem(at: root)
        }
        XCTAssertEqual(try factory.reserve(for: a.directory.computer), a.slot)
        return (first, second)
    }

    @MainActor
    func testComputerFarewellErasesOfflineQueueDespiteReplayAndPreservesNamesake() async throws {
        let (a, b) = try farewellLinks()
        let other = try await b.pair()
        let kept = try await b.sendFile([8, 9], scope: other, expecting: .accepted)
        let old = try await a.pair()
        XCTAssertNotEqual(old.assistant, other.assistant)
        XCTAssertNotEqual(old.device, other.device)
        let device = try XCTUnwrap(a.world.device?.key)
        try a.world.act { _, peer, now in try peer.post("earlier chat", now: now) }
        try await a.wait("stored history and idle relay") {
            $0.rows.first?.text == "earlier chat" && a.world.device?.acknowledged == 1 && $0.snapshot.waitingPublishes == 0
        }

        // The relay can take a real encrypted text while the peer is off.
        // The file queued next cannot even reach the relay.
        a.world.act { room, peer, _ in
            peer.stop()
            room.relay.forgetEverything()
        }
        let text = try await a.front.host.say("held by relay", scope: old)
        try await a.wait("relay receipt") { front in
            guard let row = front.rows.last, row.localID == text else { return false }
            return front.mark(of: row) == .sent
        }
        let file = try await a.queueOffline(old)
        XCTAssertEqual(try a.rows().map(\.state), [.shown, .queued, .queued])
        await b.stop()
        try a.world.act { room, peer, now in
            XCTAssertFalse(peer.isRunning)
            XCTAssertEqual(room.relay.storedEvents.filter { $0.tagValues("p").contains(old.assistant) }.count, 1)
            try peer.unpair(device, erase: true, now: now)
            XCTAssertTrue(peer.devices.isEmpty)
        }

        // With the peer detached its immediate farewell could not leave.
        // Its saved removal must answer the old device's ciphertext tomorrow.
        a.world.clock.advance(seconds: 86_400)
        let farewell = try a.world.act { room, peer, now in
            peer.start(now: now)
            XCTAssertEqual(peer.counted[LinkCounter.removedHeard.rawValue], 1)
            return try XCTUnwrap(room.relay.storedEvents.first { $0.tagValues("p").contains(old.device) }?.id)
        }
        a.computer.checkNoDelivery()
        a.world.setOffline(false)
        try await a.startWithQueue(file)
        try await a.checkRemoved(file)
        XCTAssertEqual(a.vault.erases, [old.assistant])
        XCTAssertTrue(a.world.eventsHandedOver.contains(farewell))
        try await a.reopen()
        a.world.act { room, peer, now in
            // Clear the peer's intake memory before replaying even deleted wraps.
            peer.stop()
            room.relay.forgetEverything()
            peer.start(now: now)
            let before = peer.counted[LinkCounter.removedHeard.rawValue, default: 0]
            room.replayEverything()
            peer.drainFrames(now: now)
            XCTAssertGreaterThan(peer.counted[LinkCounter.removedHeard.rawValue, default: 0], before)
            XCTAssertEqual(peer.paired.map(\.key), [device])
            XCTAssertEqual(peer.unpaired, [old.device])
        }
        await a.front.host.start()
        try await a.checkRemoved(file)
        XCTAssertEqual(a.world.connections, 0)

        try await b.reopen()
        XCTAssertEqual(try b.rows(), [kept])
        await b.front.host.start()
        try await b.wait("namesake session") { $0.snapshot.reconciled }
        XCTAssertEqual(b.front.scope, other)
        let next = try await b.front.host.say("still connected", scope: other)
        try await b.wait("namesake receipt") { $0.rows.last?.localID == next && $0.rows.last?.state == .accepted }
        XCTAssertEqual(b.world.texts, ["still connected"])
        XCTAssertEqual(b.world.act { _, peer, _ in peer.files.map(\.itemID) }, [kept.itemID])
        try await b.reopen()
        XCTAssertEqual(try b.rows().map(\.localID), [kept.localID, next])
        XCTAssertTrue(try b.document().paired)
        XCTAssertEqual(b.vault.bytes(kept), [8, 9])
        XCTAssertEqual(a.vault.erases, [old.assistant])
    }

    @MainActor
    func testComputerFarewellRetriesInterruptedEraseOfflineBeforeClearingDuty() async throws {
        let (a, _) = try farewellLinks(failFirst: true)
        let old = try await a.pair()
        let device = try XCTUnwrap(a.world.device?.key)
        let file = try await a.queueOffline(old)
        try a.world.act { _, peer, now in try peer.unpair(device, erase: true, now: now) }
        a.world.setOffline(false)
        try await a.startWithQueue(file)
        try await a.checkRemoved(file, pending: true)
        XCTAssertEqual(a.vault.erases, [old.assistant])

        a.world.setOffline(true)
        try await a.reopen()
        XCTAssertEqual(try a.document().duties, [old.assistant])
        XCTAssertEqual(a.vault.bytes(file), [1, 2, 3])
        await a.front.host.start()
        try await a.checkRemoved(file)
        try await a.reopen()
        XCTAssertTrue(try a.document().duties.isEmpty)
        await a.front.host.start()
        try await a.checkRemoved(file)
        XCTAssertEqual(a.vault.erases, [old.assistant, old.assistant])
    }

    @MainActor
    func testComputerFarewellMissingContactAlonePreservesPairingAndQueue() async throws {
        let (a, _) = try farewellLinks()
        let old = try await a.pair()
        var file = try await a.queueOffline(old)
        try await a.startWithQueue(file)
        a.world.clock.advance(seconds: 86_400)
        await a.front.host.tick()
        a.hop.run()
        XCTAssertEqual(a.front.snapshot.phase, .paired)
        XCTAssertFalse(a.front.snapshot.reconciled)
        XCTAssertFalse(a.front.snapshot.mustErase)
        XCTAssertEqual(a.front.snapshot.relaysUp, 0)
        XCTAssertEqual(a.front.scope, old)
        XCTAssertEqual(a.front.rows, [file])
        XCTAssertEqual(try a.document().items.map(\.itemID), [file.itemID])
        XCTAssertEqual(a.world.device?.key.hex, old.device)
        a.computer.checkNoDelivery()

        try await a.reopen()
        a.world.setOffline(false)
        await a.front.host.start()
        try await a.wait("original peer receipt") { $0.snapshot.reconciled && $0.rows.first?.state == .accepted }
        XCTAssertEqual(a.front.scope, old)
        try await a.reopen()
        file.state = .accepted
        XCTAssertEqual(try a.rows(), [file])
        XCTAssertEqual(a.world.act { _, peer, _ in peer.files.map(\.itemID) }, [file.itemID])
        XCTAssertTrue(try a.document().items.isEmpty)
        XCTAssertEqual(a.vault.bytes(file), [1, 2, 3])
        XCTAssertTrue(a.vault.erases.isEmpty)
    }
}

final class MultipartRetryClockTests: XCTestCase {
    private let disk = MemoryDisk()
    private let clock = ManualClock()
    private lazy var world = TestWorld(clock: clock)

    private func pairedHost() async throws -> PhoneHost {
        let url = try XCTUnwrap(URL(string: "%3Amemory%3A"))
        guard url.path == ":memory:" else { throw TestFailure.injected }
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        config.files.vault = FarewellVault(failFirst: false)
        let host = PhoneHost(keys: MemoryKeyStore(), storage: MemoryLinkStorage(disk: disk),
                             chat: SQLiteChatStore(url: url, clock: clock), factory: world.factory,
                             clock: clock, configuration: config) { _ in }
        addTeardownBlock { [world] in
            await host.stop()
            world.act { _, peer, _ in peer.stop() }
            world.settle()
        }
        await host.start()
        try await host.pair(payload: world.offer())
        try await drain(host)
        // The relay accepts every wrap, but the peer records each part
        // without answering it. Only a link retry can send it again.
        world.act { _, peer, _ in peer.deaf = true }
        return host
    }

    // Wait for the host's asynchronous file handoff and relay OKs without
    // advancing link time. The real clock only bounds a stalled test.
    private func drain(_ host: PhoneHost, awaitingBatch: Bool = false) async throws {
        let watchdog = ContinuousClock()
        let deadline = watchdog.now.advanced(by: .seconds(60))
        repeat {
            let state = await host.snapshot()
            if state.reconciled, state.remote.state != nil, state.waitingPublishes == 0,
               !awaitingBatch || state.unanswered > 0 { return }
            await Task.yield()
        } while watchdog.now < deadline
        XCTFail("The in-memory phone did not finish publishing")
        throw TestFailure.injected
    }

    private func delaySaves(by seconds: Double) {
        disk.failSaves { [clock] _, _ in
            clock.advance(seconds: seconds)
            return false
        }
    }

    private var entries: Int {
        world.act { _, peer, _ in peer.heardWhileDeaf.filter { $0 == "entry" }.count }
    }

    private func tick(_ host: PhoneHost, after seconds: Double, expecting count: Int,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        clock.advance(seconds: seconds)
        await host.tick()
        try await drain(host)
        XCTAssertEqual(entries, count, file: file, line: line)
    }

    func testMultipartRetryClockTextStartsAtHandoff() async throws {
        let host = try await pairedHost()
        let start = clock.current
        delaySaves(by: 7)
        let id = try await host.say(String(repeating: "a", count: 49_000))
        try await drain(host)
        let rows = await host.currentRows()
        XCTAssertEqual(rows.map(\.localID), [id])
        XCTAssertEqual(rows.map(\.state), [.queued])
        XCTAssertEqual(rows.map(\.sentAt), [start.milliseconds])
        XCTAssertEqual(clock.current, start.adding(seconds: 7))
        let parts = try XCTUnwrap(LinkFileProbe.read(disk.load(.app))).items.count
        XCTAssertGreaterThan(parts, 1)
        XCTAssertEqual(entries, parts)
        try await tick(host, after: 0, expecting: parts)
        try await tick(host, after: 4, expecting: parts)
        try await tick(host, after: 1, expecting: 2 * parts)
    }

    func testMultipartRetryClockInlineFileAndCaptionHaveSeparateDeadlines() async throws {
        let host = try await pairedHost()
        let start = clock.current
        delaySaves(by: 2)
        let file = OutgoingFile(bytes: [UInt8](repeating: 7, count: 37_000), name: "sample.bin",
                                mime: "application/octet-stream", fileClass: .file)
        let ids = try await host.sendFiles([file], caption: String(repeating: "b", count: 49_000))
        try await drain(host, awaitingBatch: true)
        let rows = await host.currentRows()
        XCTAssertEqual(rows.map(\.localID), ids)
        XCTAssertEqual(rows.map(\.state), [.queued, .queued])
        XCTAssertEqual(clock.current, start.adding(seconds: 4))
        let items = try XCTUnwrap(LinkFileProbe.read(disk.load(.app))).items
        let fileID = try XCTUnwrap(rows.first?.itemID)
        let captionID = try XCTUnwrap(rows.last?.itemID)
        let fileParts = items.filter { $0.itemID == fileID }.count
        let captionParts = items.filter { $0.itemID == captionID }.count
        XCTAssertGreaterThan(fileParts, 1)
        XCTAssertGreaterThan(captionParts, 1)
        XCTAssertEqual(items.count, fileParts + captionParts)
        XCTAssertEqual(entries, items.count)
        // File saved at +2, caption at +4. They become due at +7 and +9.
        try await tick(host, after: 2, expecting: items.count)
        try await tick(host, after: 1, expecting: items.count + fileParts)
        try await tick(host, after: 1, expecting: items.count + fileParts)
        try await tick(host, after: 1, expecting: 2 * items.count)
    }

    func testMultipartRetryClockFailedSaveAndSinglePartResubmission() async throws {
        let host = try await pairedHost()
        disk.failNextSaves(1)
        let id = try await host.say("short")
        let refused = await host.currentRows()
        XCTAssertEqual(refused.map(\.state), [.refused])
        XCTAssertEqual(refused.first?.code, ChatRow.unsent)
        XCTAssertTrue(try XCTUnwrap(LinkFileProbe.read(disk.load(.app))).items.isEmpty)
        try await tick(host, after: 7, expecting: 0)

        delaySaves(by: 7)
        try await host.retry(localID: id)
        try await drain(host)
        let rows = await host.currentRows()
        XCTAssertEqual(rows.map(\.itemID), refused.map(\.itemID))
        XCTAssertEqual(rows.map(\.state), [.queued])
        XCTAssertEqual(entries, 1)
        // A single part still measures its first interval from compose.
        try await tick(host, after: 0, expecting: 2)
    }
}
