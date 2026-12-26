import BrigliaLink
import XCTest

final class DirectReadQueueTests: XCTestCase {
    private final class Memory: UserDefaults {
        private var values: [String: Any] = [:]
        override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
        override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
        override func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    /// No file access or timers. Cancellation leaves the callback pending
    /// until the test explicitly returns it, just like a blocked coordinator.
    @MainActor private final class Worker {
        private(set) var starts: [String] = []
        private(set) var pending: DirectOpens.Completion?
        private(set) var cancellation: Progress?

        func queue() -> DirectOpens {
            DirectOpens { [self] url, complete in
                XCTAssertNil(pending, "Overlapping reads in one scene")
                starts.append(url.lastPathComponent)
                pending = complete
                let token = Progress(totalUnitCount: 1)
                cancellation = token
                return { token.cancel() }
            }
        }

        func finish(refused: Bool = false) throws {
            let complete = try XCTUnwrap(pending)
            let name = try XCTUnwrap(starts.last)
            pending = nil
            let file = PickedFile(data: Data([1]), name: name, mime: "text/plain", kind: .file)
            complete(refused ? .refused : .document(file))
        }
    }

    @MainActor private final class Lab {
        let root: URL
        let store: AppStore
        let worker: Worker
        let queue: DirectOpens

        init(_ root: URL, defaults: UserDefaults, link: AssistantLink) {
            self.root = root
            store = AppStore(link: link, isLive: true, updateDefaults: defaults)
            let worker = Worker()
            self.worker = worker
            queue = worker.queue()
        }

        func receive(_ name: String) {
            queue.receive(root.appendingPathComponent(name), store: store, root: root)
        }

        func advance(_ active: Bool = true) {
            queue.advance(store: store, root: root, active: active)
        }

        func dismiss() throws { queue.dismiss(try XCTUnwrap(queue.prompt?.id)) }

        func choices() throws -> (UUID, [SharedStaging.Choice]) {
            let prompt = try XCTUnwrap(queue.prompt)
            guard case .choose(let rows) = prompt.content else { throw CocoaError(.fileReadCorruptFile) }
            return (prompt.id, rows)
        }

        var names: [String] { store.composerFiles.map(\.name) }
    }

    @MainActor private func solo() throws -> MockLink {
        // Skip all demo preferences. Install one in-memory legacy chat.
        let link = MockLink(scenario: .unpaired)
        link.pair(code: "sample") { XCTAssertNil($0) }
        let id = try XCTUnwrap(link.assistants.first?.id)
        link.chatIDsForTesting[id] = "original"
        return link
    }

    @MainActor private func pair(_ first: AIChoiceLink, _ second: AIChoiceLink) -> AssistantLinkRouter {
        first.operations = .init()
        second.operations = .init()
        return AssistantLinkRouter(factory: .init(
            slots: { [.legacy, .additional(second.key)] },
            open: { slot in .init(link: slot == .legacy ? first : second) },
            association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable }))
    }

    @MainActor private func isolated(link: AssistantLink? = nil, _ body: (Lab) throws -> Void) throws {
        let name = "direct-read-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let defaults = try XCTUnwrap(Memory(suiteName: name))
        let previous = ShareIntake.owedDefaults
        ShareIntake.owedDefaults = defaults
        ShareIntake.forgetSeenDeletionsForTesting()
        defer {
            ShareIntake.owedDefaults = previous
            ShareIntake.forgetSeenDeletionsForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        try body(Lab(root, defaults: defaults, link: link ?? solo()))
    }

    @MainActor func testBurstRetainsEveryEventIncludingRepeatedURLsInOrder() throws {
        try isolated { lab in
            let names = (0..<(3 * PickedFile.maximumCount)).map { "item-\($0 / 2).txt" }
            for name in names {
                lab.receive(name)
                lab.advance()
            }
            XCTAssertEqual(lab.worker.starts, [names[0]])
            XCTAssertEqual(lab.queue.fileNumber, String(format: L("File %d of %d"), 1, names.count))
            for (index, name) in names.enumerated() {
                lab.advance()
                XCTAssertEqual(lab.worker.starts, Array(names.prefix(index + 1)))
                let change = lab.queue.change
                try lab.worker.finish()
                XCTAssertNotEqual(change, lab.queue.change)
                XCTAssertEqual(lab.worker.starts.count, index + 1)
                lab.advance()
                XCTAssertEqual(lab.names, [name])
                lab.store.detach(try XCTUnwrap(lab.store.composerFiles.first?.id))
            }
            XCTAssertEqual(lab.worker.starts, names)
            XCTAssertNil(lab.queue.prompt)
            XCTAssertNil(lab.worker.pending)
        }
    }

    @MainActor func testChooserDismissalAndOldTapCannotStartEitherRead() throws {
        let first = try AIChoiceLink()
        let second = try AIChoiceLink(extra: true)
        try isolated(link: pair(first, second)) { lab in
            lab.receive("dismissed.txt")
            lab.receive("selected.txt")
            lab.advance()
            let (old, rows) = try lab.choices()
            XCTAssertEqual(rows.count, 2)
            try lab.dismiss()
            lab.advance()
            lab.queue.choose(try XCTUnwrap(rows.last), from: old, store: lab.store)
            lab.advance()
            XCTAssertTrue(lab.worker.starts.isEmpty)
            let (fresh, choices) = try lab.choices()
            lab.queue.choose(try XCTUnwrap(choices.last), from: fresh, store: lab.store)
            XCTAssertTrue(lab.worker.starts.isEmpty)
            lab.advance()
            XCTAssertEqual(lab.worker.starts, ["selected.txt"])
            XCTAssertEqual(lab.store.currentID, second.id)
            XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(first.id)))
            let intent = lab.store.selection
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.store.selection, intent)
            XCTAssertEqual(lab.store.currentID, first.id)
            XCTAssertNil(lab.queue.prompt)
        }
    }

    @MainActor func testExpiredURLReportsExistingErrorAndHoldsNextUntilAcknowledged() throws {
        try isolated { lab in
            lab.receive("expired.txt")
            lab.receive("later.txt")
            lab.advance()
            try lab.worker.finish(refused: true)
            lab.advance()
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content,
                           .problem(L("A file you shared could not be added: it is larger than 50 MB or could not be read.")))
            XCTAssertEqual(lab.worker.starts, ["expired.txt"])
            try lab.dismiss()
            lab.advance()
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.names, ["later.txt"])
            XCTAssertNil(lab.queue.prompt)
        }
    }

    @MainActor func testCancelledCoordinatorKeepsSlotAndLateReturnWakesNextExactlyOnce() throws {
        try isolated { lab in
            lab.receive("old.txt")
            lab.advance()
            let old = try XCTUnwrap(lab.worker.pending)
            try lab.dismiss()
            XCTAssertEqual(lab.worker.cancellation?.isCancelled, true)
            lab.receive("new.txt")
            lab.advance()
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, .preparing)
            XCTAssertEqual(lab.worker.starts, ["old.txt"])
            let change = lab.queue.change
            try lab.worker.finish()
            XCTAssertNotEqual(change, lab.queue.change)
            XCTAssertEqual(lab.worker.starts, ["old.txt"])
            lab.advance()
            XCTAssertTrue(lab.names.isEmpty)
            XCTAssertEqual(lab.worker.starts, ["old.txt", "new.txt"])
            old(.refused)
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, .preparing)
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.names, ["new.txt"])
        }
    }

    @MainActor func testInactiveAndRecordingBlockBothStartAndDeliveryUntilEligible() throws {
        try isolated { lab in
            lab.receive("one.txt")
            lab.receive("two.txt")
            lab.advance(false)
            XCTAssertNil(lab.queue.prompt)
            XCTAssertTrue(lab.worker.starts.isEmpty)
            lab.advance()
            lab.advance(false)
            try lab.worker.finish()
            lab.advance(false)
            XCTAssertNil(lab.queue.prompt)
            XCTAssertTrue(lab.names.isEmpty)
            _ = lab.store.beginRecording()
            lab.advance()
            XCTAssertTrue(lab.names.isEmpty)
            XCTAssertEqual(lab.worker.starts, ["one.txt"])
            lab.store.cancelRecording()
            lab.advance()
            XCTAssertEqual(lab.names, ["one.txt"])
            XCTAssertEqual(lab.worker.starts, ["one.txt", "two.txt"])
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.names, ["one.txt", "two.txt"])
        }
    }

    @MainActor func testInactiveReturnRechecksTokenBeforeReadingSelectedSuccessor() throws {
        try isolated { lab in
            lab.receive("cancelled.txt")
            lab.receive("waiting.txt")
            lab.advance()
            try lab.dismiss()
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, .preparing)
            lab.advance(false)
            try lab.worker.finish(refused: true)
            lab.advance(false)
            XCTAssertNil(lab.queue.prompt)
            var targets = try XCTUnwrap(SharedStaging.readTargets(root: lab.root))
            let original = try XCTUnwrap(targets.targets.first)
            targets.targets[0].token = original.token + "-rotated"
            try SharedStaging.writeTargets(targets, root: lab.root)
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, .problem(L("The chat changed. The file wasn't added.")))
            XCTAssertEqual(lab.worker.starts, ["cancelled.txt"])
            XCTAssertTrue(lab.names.isEmpty)
        }
    }

    @MainActor func testSelectionLostBeforeFirstReadIsNeverRedirected() throws {
        let first = try AIChoiceLink()
        let second = try AIChoiceLink(extra: true)
        try isolated(link: pair(first, second)) { lab in
            lab.receive("chosen.txt")
            lab.advance()
            let (id, rows) = try lab.choices()
            lab.queue.choose(try XCTUnwrap(rows.last), from: id, store: lab.store)
            XCTAssertEqual(lab.store.currentID, second.id)
            second.state = .disconnected
            second.onChange?()
            let intent = lab.store.selection
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, .problem(L("The chat changed. The file wasn't added.")))
            XCTAssertEqual(lab.store.selection, intent)
            XCTAssertTrue(lab.worker.starts.isEmpty)
        }
    }

    @MainActor func testTargetReplacedDuringReadRejectsBothSelectedAndQueuedOriginals() throws {
        let link = try solo()
        try isolated(link: link) { lab in
            lab.receive("reading.txt")
            lab.advance()
            lab.receive("queued.txt")
            let intent = lab.store.selection
            link.chatIDsForTesting[lab.store.currentID] = "replacement"
            link.onChange?()
            XCTAssertTrue(ShareIntake.publishTargets(store: lab.store, root: lab.root))
            try lab.worker.finish()
            for _ in 0..<2 {
                lab.advance()
                XCTAssertEqual(lab.queue.prompt?.content, .problem(L("The chat changed. The file wasn't added.")))
                try lab.dismiss()
            }
            lab.advance()
            XCTAssertEqual(lab.worker.starts, ["reading.txt"])
            XCTAssertEqual(lab.store.selection, intent)
            XCTAssertTrue(lab.names.isEmpty)
            XCTAssertNil(lab.queue.prompt)
        }
    }

    @MainActor func testLostChoiceWhileProviderReturnsNeverDefaultsToRemainingChat() throws {
        let first = try AIChoiceLink()
        let second = try AIChoiceLink(extra: true)
        try isolated(link: pair(first, second)) { lab in
            lab.receive("first.txt")
            lab.receive("waiting.txt")
            lab.advance()
            let (id, rows) = try lab.choices()
            lab.queue.choose(try XCTUnwrap(rows.last), from: id, store: lab.store)
            lab.advance()
            try lab.dismiss()
            lab.advance()
            let (stale, oldRows) = try lab.choices()
            second.state = .disconnected
            second.onChange?()
            lab.advance()
            lab.queue.choose(try XCTUnwrap(oldRows.first), from: stale, store: lab.store)
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(try lab.choices().1.count, 1)
            XCTAssertEqual(lab.worker.starts, ["first.txt"])
            try lab.dismiss()
            lab.advance()
            XCTAssertNil(lab.queue.prompt)
            XCTAssertEqual(lab.worker.starts, ["first.txt"])
        }
    }

    @MainActor func testFullBeforeStartAndFullAtDeliveryBothRefuseWithoutDroppingNext() throws {
        try isolated { lab in
            let full = DirectOpens.Prompt.Content.problem(
                L("Only 10 files can go in one message. Some of what you shared was not added."))
            for _ in 0..<PickedFile.maximumCount {
                lab.store.attach(PickedFile(data: Data([1]), name: "held", mime: "text/plain", kind: .file))
            }
            lab.receive("full.txt")
            lab.receive("raced.txt")
            lab.receive("fits.txt")
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, full)
            XCTAssertTrue(lab.worker.starts.isEmpty)
            try lab.dismiss()
            lab.store.detach(try XCTUnwrap(lab.store.composerFiles.first?.id))
            lab.advance()
            lab.store.attach(PickedFile(data: Data([2]), name: "other", mime: "text/plain", kind: .file))
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.queue.prompt?.content, full)
            XCTAssertEqual(lab.worker.starts, ["raced.txt"])
            try lab.dismiss()
            lab.store.detach(try XCTUnwrap(lab.store.composerFiles.first?.id))
            lab.advance()
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.names.last, "fits.txt")
            XCTAssertEqual(lab.names.count, PickedFile.maximumCount)
            XCTAssertFalse(lab.names.contains("raced.txt"))
        }
    }

    @MainActor func testSceneSlotsAreIndependentEvenDuringCancellation() throws {
        try isolated { lab in
            let worker = Worker()
            let other = worker.queue()
            lab.receive("cancelled.txt")
            lab.advance()
            try lab.dismiss()
            other.receive(lab.root.appendingPathComponent("other.txt"), store: lab.store, root: lab.root)
            other.advance(store: lab.store, root: lab.root, active: true)
            XCTAssertEqual(worker.starts, ["other.txt"])
            try worker.finish()
            other.advance(store: lab.store, root: lab.root, active: true)
            try lab.worker.finish()
            lab.advance()
            XCTAssertEqual(lab.names, ["other.txt"])
        }
    }

    @MainActor func testBlockedReaderDoesNotRetainQueueOrStore() throws {
        try isolated { lab in
            let worker = Worker()
            weak var scene: DirectOpens?
            weak var owner: AppStore?
            do {
                let queue = worker.queue()
                let store = AppStore(link: try solo(), isLive: true, updateDefaults: lab.store.updateDefaults)
                scene = queue
                owner = store
                queue.receive(lab.root.appendingPathComponent("blocked.txt"), store: store, root: lab.root)
                queue.advance(store: store, root: lab.root, active: true)
                XCTAssertNotNil(worker.pending)
            }
            XCTAssertNil(scene)
            XCTAssertNil(owner)
            XCTAssertEqual(worker.cancellation?.isCancelled, true)
            try worker.finish()
            XCTAssertTrue(lab.names.isEmpty)
        }
    }
}
