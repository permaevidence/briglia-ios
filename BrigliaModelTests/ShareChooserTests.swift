import BrigliaLink
import XCTest

final class ShareChooserTests: XCTestCase {
    private typealias Staging = SharedStaging

    // The intake's existing defaults seam. All reads and writes for the
    // rotation and taken-entry journals stay in this test's dictionary.
    private final class MemoryDefaults: UserDefaults {
        private var values: [String: Any] = [:]
        override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
        override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
        override func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    @MainActor
    private func isolated(_ body: (URL, UserDefaults) throws -> Void) throws {
        let suite = "share-chooser-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let defaults = try XCTUnwrap(MemoryDefaults(suiteName: suite))
        let previous = ShareIntake.owedDefaults
        ShareIntake.owedDefaults = defaults
        ShareIntake.forgetSeenDeletionsForTesting()
        defer {
            ShareIntake.forgetSeenDeletionsForTesting()
            ShareIntake.owedDefaults = previous
            try? FileManager.default.removeItem(at: root)
        }
        try body(root, defaults)
    }

    private func chooser(_ root: URL) throws -> Staging.Chooser {
        guard case .value(let list) = Staging.offeredTargets(root: root) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try XCTUnwrap(Staging.Chooser(list, unnamed: "Connection"))
    }

    private func draft(_ root: URL) throws -> Staging.Draft {
        var copy = try Staging.begin(root: root)
        copy.texts = ["draft only"]
        return copy
    }

    private func legacy() throws -> Staging.Targets {
        let json = """
        {"targets":[{"assistant":"b","name":"Bree","token":"two"},
                    {"assistant":"a","name":"Bree","token":"one"}],
         "places":{"a":"a|first","b":"b|second"}}
        """
        return try JSONDecoder().decode(Staging.Targets.self, from: Data(json.utf8))
    }

    @MainActor
    func testLegacyLinksHaveStableHintsAndReorderingCannotRetarget() throws {
        try isolated { root, _ in
            var list = try legacy()
            try Staging.writeTargets(list, root: root)
            let shown = try chooser(root)
            XCTAssertNil(shown.automatic)
            XCTAssertEqual(shown.choices.map(\.computer), ["Connection · 2", "Connection · 1"])
            let tap = try XCTUnwrap(shown.choices.first)
            list.targets.reverse()
            try Staging.writeTargets(list, root: root)
            let refreshed = try chooser(root)
            XCTAssertEqual(refreshed.choices.map(\.computer), ["Connection · 1", "Connection · 2"])
            XCTAssertFalse(refreshed.accepts(tap, root: root))
            XCTAssertTrue(try shown.commit(draft(root), selection: tap))
            let entry = try XCTUnwrap(Staging.entries(root: root).first?.entry)
            XCTAssertEqual(entry.assistant, "b")
            XCTAssertEqual(entry.token, "two")
            XCTAssertTrue(entry.matches(chatKey: "b|second", target: list.targets[1]))
            XCTAssertFalse(entry.matches(chatKey: "b|replacement", target: list.targets[1]))
        }
    }

    @MainActor
    func testSoloLegacyUpgradeKeepsTokenAndStagesInComposerOnce() throws {
        try isolated { root, defaults in
            // The empty mock skips demo preferences. Install one sample link.
            let link = MockLink(scenario: .unpaired)
            link.pair(code: "sample") { XCTAssertNil($0) }
            let id = try XCTUnwrap(link.assistants.first?.id)
            link.chatIDsForTesting[id] = "solo"
            let store = AppStore(link: link, isLive: true, updateDefaults: defaults)
            let original = Staging.Target(assistant: id, name: "Bree", token: "original")
            let list = Staging.Targets(targets: [original], places: [id: id + "|solo"])
            try Staging.writeTargets(list, root: root)
            let shown = try chooser(root)
            XCTAssertTrue(try shown.commit(draft(root), selection: XCTUnwrap(shown.automatic)))
            store.composerText = "already here"
            XCTAssertEqual(ShareIntake.takeIn(store: store, root: root).texts, 1)
            XCTAssertEqual(store.composerText, "already here\ndraft only")
            XCTAssertEqual(ShareIntake.takeIn(store: store, root: root).texts, 0)
            XCTAssertEqual(Staging.readTargets(root: root)?.targets.first?.token, "original")
            XCTAssertTrue(store.messages.isEmpty)
        }
    }

    @MainActor
    func testIncompleteDuplicateAndUnreadableListsNeverBecomeSolo() throws {
        try isolated { root, _ in
            XCTAssertEqual(Staging.offeredTargets(root: root), .missing)
            let list = try legacy()
            var invalid = [Staging.Targets(targets: [], places: [:])]
            var missing = list
            missing.places["b"] = nil
            invalid.append(missing)
            var extra = list
            extra.targets.removeLast()
            invalid.append(extra)
            var wrong = list
            wrong.places["a"] = "b|second"
            invalid.append(wrong)
            var duplicate = list
            duplicate.targets[0] = list.targets[1]
            invalid.append(duplicate)
            var emptyToken = list
            emptyToken.targets[0].token = ""
            invalid.append(emptyToken)
            for value in invalid {
                XCTAssertNil(Staging.Chooser(value, unnamed: "Connection"))
            }
            try Staging.writeTargets(list, root: root)
            let shown = try chooser(root)
            try Data("{".utf8).write(to: root.appendingPathComponent("targets.json"))
            XCTAssertEqual(Staging.offeredTargets(root: root), .unreadable)
            XCTAssertFalse(try shown.commit(draft(root), selection: shown.choices[0]))
            XCTAssertTrue(Staging.entries(root: root).isEmpty)
        }
    }

    @MainActor
    func testMissingTargetStaleTokenChangedChatAndNewSecondTargetRefuseCommit() throws {
        try isolated { root, _ in
            var list = try legacy()
            list.targets[0].binding = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
            try Staging.writeTargets(list, root: root)
            let shown = try chooser(root)
            let choice = shown.choices[0]
            XCTAssertTrue(shown.accepts(choice, root: root))
            var solo = list
            solo.targets.removeFirst()
            solo.places["b"] = nil
            var rotated = list
            rotated.targets[0].token = "new"
            var changed = list
            changed.places["b"] = "b|other"
            var unbound = list
            unbound.targets[0].binding = nil
            var renamed = list
            renamed.targets[0].name = "New name"
            for stale in [rotated, changed, unbound, renamed, solo] {
                try Staging.writeTargets(stale, root: root)
                let copy = try draft(root)
                XCTAssertFalse(try shown.commit(copy, selection: choice))
                XCTAssertFalse(FileManager.default.fileExists(atPath: copy.folder.path))
            }
            let automatic = try chooser(root)
            try Staging.writeTargets(list, root: root)
            XCTAssertFalse(try automatic.commit(draft(root), selection: XCTUnwrap(automatic.automatic)))
            XCTAssertTrue(Staging.entries(root: root).isEmpty)
        }
    }

    @MainActor
    func testCancellationInvalidatesDelayedTapAndAbandonsCopy() throws {
        try isolated { root, _ in
            try Staging.writeTargets(legacy(), root: root)
            let shown = try chooser(root)
            let tap = shown.choices[1]
            let copy = try draft(root)
            shown.cancel()
            XCTAssertFalse(shown.accepts(tap, root: root))
            XCTAssertFalse(try shown.commit(copy, selection: tap))
            XCTAssertFalse(FileManager.default.fileExists(atPath: copy.folder.path))
            XCTAssertTrue(Staging.entries(root: root).isEmpty)
        }
    }

    @MainActor
    private final class Lab {
        let a: AIChoiceLink
        let b: AIChoiceLink
        let store: AppStore
        let root: URL
        private var serial = 0

        init(_ root: URL, _ defaults: UserDefaults) throws {
            let first = try AIChoiceLink()
            let second = try AIChoiceLink(extra: true)
            a = first
            b = second
            self.root = root
            // Reuse two independent in-memory endpoints as two mains.
            second.operations.picker = nil
            let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(second.key)] },
                open: { slot in .init(link: slot == .legacy ? first : second) },
                association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
            store = AppStore(link: AssistantLinkRouter(factory: factory), isLive: true, updateDefaults: defaults)
            try directory(a)
            try directory(b)
        }

        func directory(_ link: AIChoiceLink, name: String = "Bree", computer: String = "Station",
                       generation: String = "first", revision: Int64 = 1) throws {
            let main = try AssistantIdentity(id: "default", generation: generation, key: link.key)
            let row = try ComputerDirectory.Entry(identity: main, character: .bree, name: name, state: .free)
            link.operations.directory = try ComputerDirectory(computer: link.key, revision: revision,
                                                               name: computer, reason: nil, entries: [row])
            link.onChange?()
        }

        func publish() -> Bool {
            ShareIntake.publishTargets(store: store, root: root) {
                self.serial += 1
                return "token-\(self.serial)"
            }
        }
    }

    @MainActor
    func testTwoBreesOnSameNamedComputersFollowPanelAcrossChatSwitch() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            XCTAssertTrue(lab.publish())
            let shown = try chooser(root)
            XCTAssertNil(shown.automatic)
            XCTAssertEqual(shown.choices.map(\.name), ["Bree", "Bree"])
            XCTAssertEqual(shown.choices.map(\.computer), ["Station · 1", "Station · 2"])
            let tap = shown.choices[0]
            let copy = try draft(root)
            XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.b.id)))
            XCTAssertTrue(lab.publish())
            XCTAssertTrue(try shown.commit(copy, selection: tap))
            XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 0)
            XCTAssertEqual(lab.store.currentID, lab.b.id)
            let entry = try XCTUnwrap(Staging.entries(root: root).first?.entry)
            XCTAssertEqual(entry.assistant, lab.a.id)
            XCTAssertEqual(entry.token, "token-1")
            XCTAssertNotNil(entry.binding)
            XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.a.id)))
            XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 1)
            XCTAssertTrue(Staging.entries(root: root).isEmpty)
        }
    }

    @MainActor
    func testExtraRequiresMatchingMembershipAndPublishesOnlyDisplayAndOpaqueBinding() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            let extra = try AssistantIdentity(id: "notes", generation: "second", key: lab.b.key)
            let primary = try ComputerDirectory.Entry(identity: lab.a.identity, character: .bree,
                                                      name: "Bree", state: .free)
            let member = try ComputerDirectory.Entry(identity: extra, character: .ginger,
                                                     name: "Notes", state: .working)
            lab.a.operations.directory = try ComputerDirectory(computer: lab.a.key, revision: 2,
                name: "Office", reason: nil, entries: [primary, member])
            lab.b.operations.directory = nil
            lab.b.operations.picker = try lab.b.snapshot()
            lab.b.onChange?()
            // Same assistant key, but the link still reports a different profile and generation.
            XCTAssertFalse(lab.publish())
            XCTAssertNil(Staging.readTargets(root: root))
            lab.b.operations.picker = try lab.b.snapshot(target: extra)
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            let shown = try chooser(root)
            XCTAssertEqual(shown.choices.map(\.name), ["Bree", "Notes"])
            XCTAssertEqual(shown.choices.map(\.computer), ["Office", "Office"])
            let targets = try XCTUnwrap(Staging.readTargets(root: root))
            let destination = targets.targets[1]
            XCTAssertNotNil(destination.binding)
            let data = try JSONEncoder().encode(destination)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(fields.removeValue(forKey: "assistant"), lab.b.id)
            XCTAssertEqual(fields.removeValue(forKey: "token"), "token-2")
            XCTAssertEqual(fields.removeValue(forKey: "name"), "Notes")
            XCTAssertEqual(fields.removeValue(forKey: "computer"), "Office")
            let opaque = try XCTUnwrap(fields.removeValue(forKey: "binding"))
            XCTAssertNotNil(UUID(uuidString: opaque))
            XCTAssertTrue(fields.isEmpty)
            XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[1]))
            let entry = try XCTUnwrap(Staging.entries(root: root).first?.entry)
            var other = destination
            other.binding = targets.targets[0].binding
            XCTAssertFalse(entry.matches(chatKey: try XCTUnwrap(targets.places[lab.b.id]), target: other))
            lab.b.operations.picker = try lab.b.snapshot()
            lab.b.onChange?()
            XCTAssertFalse(lab.publish())
            XCTAssertEqual(Staging.readTargets(root: root), targets)
            XCTAssertEqual(Staging.entries(root: root).count, 1)
        }
    }

    @MainActor
    func testChildChangedBeforeRouterReportCannotDropItsStagedShare() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            XCTAssertTrue(lab.publish())
            let shown = try chooser(root)
            XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[1]))
            let before = Staging.readTargets(root: root)
            lab.b.scope.wipe += 1
            XCTAssertTrue(lab.store.stateKnown)
            XCTAssertFalse(lab.publish())
            XCTAssertEqual(Staging.readTargets(root: root), before)
            XCTAssertEqual(Staging.entries(root: root).count, 1)
            XCTAssertFalse(shown.accepts(shown.choices[0], root: root))
        }
    }

    @MainActor
    func testRenameInvalidatesDisplayedRowButKeepsStagedShareAndToken() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            try lab.directory(lab.b, computer: "Office", revision: 2)
            XCTAssertTrue(lab.publish())
            let shown = try chooser(root)
            XCTAssertEqual(shown.choices.map(\.computer), ["Station", "Office"])
            XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[1]))
            let before = try XCTUnwrap(Staging.readTargets(root: root))
            try lab.directory(lab.b, name: "Notes", computer: "Home", revision: 3)
            XCTAssertTrue(lab.publish())
            XCTAssertFalse(shown.accepts(shown.choices[1], root: root))
            let after = try XCTUnwrap(Staging.readTargets(root: root))
            XCTAssertEqual(after.targets.map(\.token), before.targets.map(\.token))
            XCTAssertEqual(after.targets.map(\.binding), before.targets.map(\.binding))
            XCTAssertEqual(after.targets[1].name, "Notes")
            XCTAssertEqual(after.targets[1].computer, "Home")
            XCTAssertEqual(Staging.entries(root: root).count, 1)
        }
    }

    @MainActor
    func testPartialComputerBlocksPriorSoloAndPreservesBothTargetsOnRecovery() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            lab.b.state = .disconnected
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            let solo = try chooser(root)
            XCTAssertNotNil(solo.automatic)
            lab.b.state = .idle
            lab.b.stateKnown = false
            lab.b.onChange?()
            XCTAssertFalse(lab.publish())
            XCTAssertEqual(Staging.offeredTargets(root: root), .unreadable)
            XCTAssertFalse(solo.accepts(try XCTUnwrap(solo.automatic), root: root))
            lab.b.stateKnown = true
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            let both = try chooser(root)
            XCTAssertNil(both.automatic)
            XCTAssertTrue(try both.commit(draft(root), selection: both.choices[1]))
            let verified = Staging.readTargets(root: root)
            lab.b.stateKnown = false
            lab.b.onChange?()
            XCTAssertFalse(lab.publish())
            XCTAssertEqual(Staging.readTargets(root: root), verified)
            XCTAssertEqual(Staging.entries(root: root).count, 1)
            lab.b.stateKnown = true
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            XCTAssertEqual(Staging.readTargets(root: root), verified)
            XCTAssertEqual(Staging.entries(root: root).count, 1)
        }
    }

    @MainActor
    func testAComputerThatIsOffStaysAChoiceWithTheNamesItLastSent() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            XCTAssertTrue(lab.publish())
            let targets = Staging.readTargets(root: root)
            lab.b.operations.known = lab.b.operations.directory
            lab.b.operations.directory = nil
            lab.b.operations.picker = nil
            lab.b.operations.access = nil
            lab.b.state = .offline(since: .distantPast)
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            XCTAssertEqual(Staging.readTargets(root: root), targets)
            XCTAssertEqual(ShareIntake.OpenOffer(store: lab.store, root: root)?.choices.count, 2)
            let shown = try chooser(root)
            XCTAssertEqual(shown.choices.count, 2)
            // One for each: the other computer's is taken as always, and this
            // one's waits for its chat, also when the computer is back first.
            XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[0]))
            XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[1]))
            XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 1)
            XCTAssertEqual(Staging.entries(root: root).map { $0.entry.assistant }, [lab.b.id])
            lab.b.operations.directory = lab.b.operations.known
            lab.b.renewAccess()
            lab.b.state = .idle
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            XCTAssertEqual(Staging.readTargets(root: root), targets)
            XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.b.id)))
            XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 1)
        }
    }

    /// The phone is connected to an additional assistant only, not to the
    /// first one of its computer. That computer is off after a restart of
    /// the app. `saved`: which assistant it was, as saved with its pairing.
    @MainActor
    func testAnAssistantConnectedByItselfHoldsUpNoShareWhileItsComputerIsOff() throws {
        let computer = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        for saved in ["the same", "not read yet", "another"] {
            try isolated { root, defaults in
                let before = try Lab(root, defaults)
                before.b.operations.directory = nil
                before.b.operations.picker = try PickerSnapshot(
                    context: PickerBasis(computer: computer, target: before.b.identity, basis: String(repeating: "a", count: 64)),
                    providers: before.b.providers, active: "chatgpt", change: nil)
                before.b.onChange?()
                XCTAssertTrue(before.publish())
                let targets = try XCTUnwrap(Staging.readTargets(root: root))
                XCTAssertEqual(targets.targets.map(\.assistant), [before.a.id, before.b.id])
                XCTAssertNotNil(targets.targets[1].binding)
                let shown = try chooser(root)
                for choice in shown.choices { XCTAssertTrue(try shown.commit(draft(root), selection: choice)) }

                ShareIntake.forgetSeenDeletionsForTesting()
                let lab = try Lab(root, defaults)
                lab.b.operations = .init()
                lab.b.state = .offline(since: .distantPast)
                if saved != "not read yet" {
                    lab.b.operations.owner = AssistantJournal.Owner(scope: lab.b.scope, pairing: 1)
                    lab.b.operations.computer = computer
                    let generation = saved == "the same" ? "first" : "replacement"
                    lab.b.operations.identity = try AssistantIdentity(id: "work", generation: generation, key: lab.b.key)
                }
                lab.b.onChange?()
                XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.a.id)))
                XCTAssertEqual(lab.publish(), saved != "another", saved)
                XCTAssertEqual(Staging.readTargets(root: root), targets, saved)
                XCTAssertEqual(Staging.entries(root: root).count, 2, saved)
                // The other computer's chat takes what is for it, and this
                // one's waits for its own.
                guard saved != "another" else {
                    XCTAssertEqual(Staging.offeredTargets(root: root), .unreadable)
                    XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 0)
                    return
                }
                XCTAssertEqual(try chooser(root).choices.count, 2)
                XCTAssertEqual(ShareIntake.OpenOffer(store: lab.store, root: root)?.choices.count, 2, saved)
                XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 1)
                XCTAssertEqual(Staging.entries(root: root).map { $0.entry.assistant }, [lab.b.id])
                XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.b.id)))
                XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 1)
                XCTAssertTrue(Staging.entries(root: root).isEmpty)
            }
        }
    }

    /// Connected again, its AI choices aren't there at once.
    @MainActor
    func testAnAssistantConnectedByItselfHoldsUpNoFileUntilItsChoicesArrive() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            lab.b.operations.directory = nil
            lab.b.operations.refreshing = true
            lab.b.operations.owner = AssistantJournal.Owner(scope: lab.b.scope, pairing: 1)
            lab.b.operations.computer = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
            lab.b.operations.identity = lab.b.identity
            lab.b.onChange?()
            XCTAssertTrue(lab.publish())
            XCTAssertEqual(ShareIntake.OpenOffer(store: lab.store, root: root)?.choices.count, 2)
            // One whose membership isn't known is still waited for.
            lab.b.operations.owner = nil
            lab.b.operations.computer = nil
            lab.b.operations.identity = nil
            lab.b.onChange?()
            XCTAssertNil(ShareIntake.OpenOffer(store: lab.store, root: root))
        }
    }

    @MainActor
    func testLostOrChangedBindingCannotConsumeOrDeleteStagedShare() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            XCTAssertTrue(lab.publish())
            let shown = try chooser(root)
            XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[1]))
            XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.b.id)))
            lab.b.operations.directory = nil
            lab.b.onChange?()
            XCTAssertFalse(lab.publish())
            try lab.directory(lab.b, generation: "replacement", revision: 2)
            XCTAssertFalse(lab.publish())
            XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 0)
            XCTAssertEqual(Staging.entries(root: root).count, 1)
            try lab.directory(lab.b)
            XCTAssertEqual(ShareIntake.takeIn(store: lab.store, root: root).texts, 1)
        }
    }

    @MainActor
    func testWipeAndNewPairingRotateOnlyTheAffectedChat() throws {
        try isolated { root, defaults in
            let lab = try Lab(root, defaults)
            XCTAssertTrue(lab.publish())
            for change in ["wipe", "new pairing"] {
                let shown = try chooser(root)
                let before = try XCTUnwrap(Staging.readTargets(root: root))
                XCTAssertTrue(try shown.commit(draft(root), selection: shown.choices[0]))
                if change == "wipe" { lab.a.scope.wipe += 1 }
                else { lab.a.scope.device = "another-phone" }
                lab.a.renewAccess()
                lab.a.onChange?()
                XCTAssertTrue(lab.publish())
                let after = try XCTUnwrap(Staging.readTargets(root: root))
                XCTAssertNotEqual(before.targets[0].token, after.targets[0].token)
                XCTAssertEqual(before.targets[1], after.targets[1])
                XCTAssertFalse(shown.accepts(shown.choices[0], root: root))
                XCTAssertTrue(Staging.entries(root: root).isEmpty)
            }
        }
    }
}
