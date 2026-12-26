import BrigliaLink
import XCTest

final class NewAssistantTests: XCTestCase {
    @MainActor
    fileprivate final class Lab {
        let main: AIChoiceLink
        let extra: AIChoiceLink
        let child: AssistantIdentity
        let flow: NewAssistantFlow
        let source: AssistantPanel.Creation
        var store: AppStore { flow.store }

        init() throws {
            let main = try AIChoiceLink()
            let extra = try AIChoiceLink(extra: true)
            self.main = main
            self.extra = extra
            child = try AssistantIdentity(id: "new", generation: "second", key: extra.key)
            extra.operations.picker = try extra.snapshot(target: child)
            let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(extra.key)] },
                open: { slot in .init(link: slot == .legacy ? main : extra) },
                association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
            let router = AssistantLinkRouter(factory: factory)
            let store = AppStore(link: router, isLive: true)
            flow = NewAssistantFlow(store: store, link: router)
            source = .init(main: try XCTUnwrap(store.captureChat(main.id)), revision: "5")
            try roster()
        }

        func roster(revision: Int64 = 5, reason: ComputerDirectory.Block? = nil,
                    member: AssistantIdentity? = nil, mainState: ComputerDirectory.State = .free) throws {
            var entries = [try ComputerDirectory.Entry(identity: main.identity, character: .bree,
                                                        name: "Primary", state: mainState)]
            if let member {
                entries.append(try .init(identity: member, character: .ginger, name: "Ginger", state: .free))
            }
            if reason == .full {
                for (offset, character) in AssistantCharacter.allCases.dropFirst().enumerated() {
                    let identity = try AssistantIdentity(id: "row\(offset)", generation: "g\(offset)", key: nil)
                    entries.append(try .init(identity: identity, character: character, name: "Row \(offset)", state: .off))
                }
            }
            main.operations.directory = try ComputerDirectory(computer: main.key, revision: revision,
                                                               name: "Desktop", reason: reason, entries: entries)
            main.onChange?()
        }

        func prepare() -> NewAssistantModel { flow.prepare(source) }

        func submit() async throws -> (NewAssistantModel, AssistantOperation) {
            let model = prepare()
            let displayed = try XCTUnwrap(model.button)
            await model.apply(displayed)
            return (model, try XCTUnwrap(main.submissions.first))
        }

        func settle(_ operation: AssistantOperation, as identity: AssistantIdentity) throws {
            main.renewAccess()
            main.operations.pending = nil
            main.operations.receipt = try AssistantOperationResult(for: operation, code: .applied,
                                                                    resolved: identity, revision: 6)
            main.onChange?()
        }
    }

    @MainActor
    func testOnlyFreeCharactersAndEditableWireNames() throws {
        let lab = try Lab()
        try lab.roster(member: lab.child)
        let model = lab.prepare()
        XCTAssertEqual(model.state, .editing)
        XCTAssertEqual(model.free, [.tofu, .domino, .rigatoni, .hugo, .mango, .verdi])
        XCTAssertEqual(model.name, "Tofu")
        model.select(.bree)
        XCTAssertEqual(model.character, .tofu)
        model.select(.domino)
        XCTAssertEqual(model.name, "Domino")
        model.rename("Project")
        XCTAssertEqual(model.name, "Project")
        model.select(.mango)
        XCTAssertEqual(model.name, "Project", "another picture took the typed name")
        model.rename("")
        model.select(.mango)
        XCTAssertEqual(model.name, "Mango")
        for invalid in ["", " ", "line\nbreak", "ConFirm", "Confirm ", "PRIMARY", "Primary ", "ginger",
                        String(repeating: "x", count: 41), "a" + String(repeating: "\u{301}", count: 600)] {
            model.rename(invalid)
            XCTAssertFalse(model.nameAvailable)
            XCTAssertNotNil(model.nameProblem, "a refused name must say what to change")
            XCTAssertNil(model.button)
        }
        for (name, words) in [("", "Enter a name."), (" ", "Enter a name."),
                              ("ConFirm", "“confirm” is reserved. Choose another name."),
                              ("PRIMARY", "This name is already in use. Choose another one."),
                              ("Primary ", "This name is already in use. Choose another one."),
                              ("line\nbreak", "The name must be on one line, without special characters."),
                              (String(repeating: "x", count: 41), "Use at most 40 characters.")] {
            model.rename(name)
            XCTAssertEqual(model.nameProblem, L(words))
        }
        let valid = String(repeating: "è", count: 40)
        model.rename(valid)
        XCTAssertEqual(model.button?.operation.action, .create(name: valid, character: .mango, choice: nil))
        // Keyboards add a space after a suggested word.
        model.rename(" " + valid + " ")
        XCTAssertNil(model.nameProblem)
        XCTAssertEqual(model.button?.operation.action, .create(name: valid, character: .mango, choice: nil))
        model.rename("My ")
        XCTAssertEqual(model.name, "My ", "the space is needed for the next word")
        XCTAssertEqual(model.finalName, "My")
        model.rename("Mango ")
        model.select(.domino)
        XCTAssertEqual(model.name, "Domino", "the picture's own name with a space isn't a typed name")
    }

    @MainActor
    func testUnsupportedOldLinkMissingPickerAndEmptyProviders() throws {
        let lab = try Lab()
        let report = lab.main.operations
        lab.main.operations = .init()
        XCTAssertEqual(lab.prepare().state, .unsupported)
        lab.main.operations = report
        // The list is there: its AI settings are only not there yet.
        lab.main.operations.picker = nil
        XCTAssertEqual(lab.prepare().state, .loading)
        lab.main.operations.picker = try PickerSnapshot(context: XCTUnwrap(report.picker).context,
                                                        providers: [], active: nil)
        let empty = lab.prepare()
        XCTAssertEqual(empty.state, .empty)
        XCTAssertNil(empty.button)
        XCTAssertEqual(empty.accounts()?.source, lab.source.main)
        XCTAssertNil(empty.accounts())
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertEqual(lab.store.target, lab.source.main)
    }

    @MainActor
    func testMissingActiveModelRequiresExplicitChoice() throws {
        let lab = try Lab()
        let basis = try XCTUnwrap(lab.main.operations.picker?.context)
        lab.main.operations.picker = try PickerSnapshot(context: basis, providers: lab.main.providers, active: nil)
        let model = lab.prepare()
        XCTAssertNil(model.inheritedModel)
        XCTAssertNil(model.button)
        model.chooseAI()
        let page = try XCTUnwrap(model.picker)
        let editor = AIChoiceDraft(context: page.context)
        editor.visible = true
        XCTAssertNil(editor.provider)
        editor.selectProvider("chatgpt")
        let value = try XCTUnwrap(editor.candidate(in: lab.store))
        model.accept(try XCTUnwrap(editor.chooseForCreation(value, in: lab.store)), from: page)
        XCTAssertEqual(model.button?.operation.action, .create(name: "Ginger", character: .ginger, choice: value))
    }

    @MainActor
    func testRosterBlocksFullBusyOffAndUnrelatedWrites() throws {
        let lab = try Lab()
        let cases: [(ComputerDirectory.Block, NewAssistantModel.State)] = [
            (.full, .full), (.busy, .busy), (.unavailable, .unavailable), (.updateHost, .updateHost)
        ]
        for (reason, state) in cases {
            try lab.roster(reason: reason)
            let model = lab.prepare()
            XCTAssertEqual(model.state, state)
            if reason == .full { XCTAssertTrue(model.free.isEmpty) }
            XCTAssertNil(model.button)
        }
        try lab.roster(mainState: .off)
        XCTAssertEqual(lab.prepare().state, .unavailable)
        try lab.roster(mainState: .working)
        lab.main.state = .working(step: "", since: .distantPast)
        lab.main.onChange?()
        XCTAssertNotNil(lab.prepare().button)
        lab.main.operations.enrolling = lab.child
        XCTAssertEqual(lab.prepare().state, .busy)
        lab.main.operations.enrolling = nil
        lab.main.operations.pending = try AssistantOperation(operationID: "other", computer: lab.main.key,
            target: lab.main.identity, revision: 5, action: .edit(name: "Other", character: nil))
        lab.main.operations.retryable = true
        let busy = lab.prepare()
        XCTAssertEqual(busy.state, .busy)
        XCTAssertNil(busy.button)
    }

    @MainActor
    func testDefaultInheritsFromActualMainWhileAnotherChatIsSelected() async throws {
        let lab = try Lab()
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
        let model = lab.prepare()
        XCTAssertEqual(model.mainName, "Primary")
        XCTAssertEqual(model.inheritedModel, "Small")
        XCTAssertEqual(model.computerName, "Desktop")
        let displayed = try XCTUnwrap(model.button)
        XCTAssertEqual(displayed.access, lab.main.operations.access)
        XCTAssertEqual(displayed.operation.target, lab.main.identity)
        XCTAssertEqual(displayed.operation.computer, lab.main.key)
        XCTAssertEqual(displayed.operation.revision, 5)
        XCTAssertEqual(displayed.operation.action, .create(name: "Ginger", character: .ginger, choice: nil))
        await model.apply(displayed)
        XCTAssertNil(model.button)
        await model.apply(displayed)
        XCTAssertEqual(lab.main.submissions, [displayed.operation])
        XCTAssertEqual(lab.main.operations.pending, displayed.operation)
        XCTAssertEqual(model.state, .waiting)
        XCTAssertNil(model.takeCompletion())
        XCTAssertTrue(lab.extra.submissions.isEmpty)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
    }

    @MainActor
    func testCreationPickerAndOldCallbacksCannotPickOnMain() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.chooseAI()
        let old = try XCTUnwrap(model.picker)
        let draft = AIChoiceDraft(context: old.context)
        draft.visible = true
        draft.selectModel("large")
        let displayed = try XCTUnwrap(draft.candidate(in: lab.store))
        let result = try XCTUnwrap(draft.chooseForCreation(displayed, in: lab.store))
        model.cancelPicker(old)
        model.chooseAI()
        let fresh = try XCTUnwrap(model.picker)
        model.accept(result, from: old)
        XCTAssertNil(model.choice)
        XCTAssertNil(model.accounts(from: old))
        XCTAssertNil(model.button)
        model.accept(result, from: fresh)
        XCTAssertEqual(model.choice?.choice, displayed)
        model.inherit()
        XCTAssertNil(model.choice)
        model.accept(result, from: fresh)
        XCTAssertNil(model.choice)
        model.chooseAI()
        model.accept(result, from: try XCTUnwrap(model.picker))
        let apply = try XCTUnwrap(model.button)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        await model.apply(apply)
        XCTAssertEqual(lab.main.submissions.map(\.action), [.create(name: "Ginger", character: .ginger, choice: displayed)])
        XCTAssertTrue(lab.extra.submissions.isEmpty)
    }

    @MainActor
    func testExactHostEvidenceRecheckedAtApply() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.chooseAI()
        let page = try XCTUnwrap(model.picker)
        let draft = AIChoiceDraft(context: page.context)
        draft.visible = true
        draft.selectProvider("openrouter")
        let lookup = try XCTUnwrap(draft.lookup)
        await draft.ask(lookup, in: lab.store)
        let hosts = try PickerHosts(query: lookup.query, model: lab.main.providers[1].models[0], rows: [])
        lab.main.finish(hosts)
        draft.observe(lab.main.operations)
        let value = try XCTUnwrap(draft.candidate(in: lab.store))
        let result = try XCTUnwrap(draft.chooseForCreation(value, in: lab.store))
        model.accept(result, from: page)
        let apply = try XCTUnwrap(model.button)
        XCTAssertEqual(value.selection.host, .preset)
        lab.main.finish(nil)
        XCTAssertNil(model.button)
        await model.apply(apply)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testStaleDirectoryAccessPickerOwnerAndSessionAreNeverRebased() async throws {
        for change in 0...10 {
            let lab = try Lab()
            XCTAssertNil(lab.flow.prepare(.init(main: lab.source.main, revision: "4")).button)
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            switch change {
            case 0: lab.main.renewAccess()
            case 1: lab.main.renewAccess(epoch: 2)
            case 2: lab.main.operations.picker = try lab.main.snapshot(basis: "b")
            case 3: try lab.roster(revision: 6)
            case 4: try lab.roster(member: lab.child)
            case 5: lab.main.generation += 1
            case 6: lab.main.scope.wipe += 1
            case 7: lab.main.operations.picker = lab.extra.operations.picker
            case 8: lab.main.operations.access = lab.extra.operations.access
            case 9: lab.main.recording = true
            default:
                let replacement = try AssistantIdentity(id: "default", generation: "replacement", key: lab.main.key)
                lab.main.operations.picker = try lab.main.snapshot(target: replacement)
            }
            XCTAssertNil(model.button)
            await model.apply(displayed)
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    /// The field writes its text once more when the tap closes the keyboard.
    @MainActor
    func testTheTapThatClosesTheKeyboardCreates() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.rename("Studio")
        let button = try XCTUnwrap(model.button)
        model.rename("Studio")
        await model.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
    }

    @MainActor
    func testTheFormOutlivesALostConnectionAndCreatesOnlyWithTheNewList() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.rename("Stu")
        let old = try XCTUnwrap(model.button)
        lab.main.operations = .init()
        lab.main.onChange?()
        model.refresh()
        XCTAssertTrue(model.paused)
        XCTAssertNil(model.button)
        model.rename("Studio")
        lab.main.renewAccess()
        lab.main.operations.refreshing = true
        model.refresh()
        XCTAssertTrue(model.paused)
        XCTAssertNil(model.button)
        lab.main.operations.refreshing = false
        lab.main.operations.picker = try lab.main.snapshot(basis: "b")
        // Another phone took Ginger in the meantime.
        try lab.roster(revision: 6, member: lab.child)
        model.refresh()
        XCTAssertEqual(model.state, .editing)
        XCTAssertFalse(model.paused)
        XCTAssertEqual(model.name, "Studio")
        XCTAssertEqual(model.character, .tofu)
        await model.apply(old)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        let button = try XCTUnwrap(model.button)
        XCTAssertEqual(button.operation.revision, 6)
        XCTAssertEqual(button.operation.action, .create(name: "Studio", character: .tofu, choice: nil))
        await model.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
    }

    @MainActor
    func testAFormOpenedBeforeTheAISettingsArrivedTakesThemAndCreates() async throws {
        let lab = try Lab()
        let picker = lab.main.operations.picker
        lab.main.operations.picker = nil
        lab.main.operations.refreshing = true
        lab.main.onChange?()
        let model = lab.prepare()
        XCTAssertEqual(model.state, .loading)
        XCTAssertTrue(model.loading)
        XCTAssertNil(model.button)
        // The form can be filled in meanwhile.
        XCTAssertTrue(model.paused)
        XCTAssertTrue(model.nameAvailable)
        model.select(.verdi)
        model.rename("Studio")
        lab.main.operations.picker = picker
        lab.main.operations.refreshing = false
        lab.main.renewAccess()
        lab.main.onChange?()
        model.refresh()
        XCTAssertEqual(model.state, .editing)
        XCTAssertNotNil(model.inheritedModel)
        let button = try XCTUnwrap(model.button)
        XCTAssertEqual(button.operation.action, .create(name: "Studio", character: .verdi, choice: nil))
        await model.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
    }

    @MainActor
    func testAnAIChoiceFromAnOldListIsRenewedOrAskedAgain() async throws {
        for router in [false, true] {
            let lab = try Lab()
            let model = lab.prepare()
            model.chooseAI()
            let page = try XCTUnwrap(model.picker)
            let draft = AIChoiceDraft(context: page.context)
            draft.visible = true
            if router {
                draft.selectProvider("openrouter")
                let lookup = try XCTUnwrap(draft.lookup)
                await draft.ask(lookup, in: lab.store)
                lab.main.finish(try PickerHosts(query: lookup.query, model: lab.main.providers[1].models[0], rows: []))
                draft.observe(lab.main.operations)
            } else {
                draft.selectModel("large")
            }
            let value = try XCTUnwrap(draft.candidate(in: lab.store))
            model.accept(try XCTUnwrap(draft.chooseForCreation(value, in: lab.store)), from: page)
            XCTAssertNotNil(model.button)
            lab.main.renewAccess()
            lab.main.operations.hosts = nil
            lab.main.operations.picker = try lab.main.snapshot(basis: "b")
            model.refresh()
            XCTAssertEqual(model.state, .editing)
            XCTAssertEqual(model.choice?.choice.selection, value.selection)
            if router {
                XCTAssertNil(model.button, "hosts that were not looked up again were offered")
                model.inherit()
                XCTAssertNotNil(model.button)
            } else {
                XCTAssertEqual(model.choice?.choice.basis, String(repeating: "b", count: 64))
                XCTAssertNotNil(model.button)
            }
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    @MainActor
    func testTheFormNeverMovesToAnotherPairingOrChat() async throws {
        for change in 0...3 {
            let lab = try Lab()
            let model = lab.prepare()
            let old = try XCTUnwrap(model.button)
            switch change {
            case 0: lab.main.renewAccess(epoch: 2)
            case 1:
                let replacement = try AssistantIdentity(id: "default", generation: "replacement", key: lab.main.key)
                lab.main.operations.picker = try lab.main.snapshot(target: replacement)
            case 2: lab.main.scope.wipe += 1; lab.main.renewAccess()
            default: XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
            }
            lab.main.onChange?()
            model.refresh()
            XCTAssertNil(model.button)
            await model.apply(old)
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    @MainActor
    func testOldSheetOldFieldsAndSelectionRoundTripCannotApply() async throws {
        let lab = try Lab()
        let old = lab.prepare()
        let first = try XCTUnwrap(old.button)
        let model = lab.prepare()
        await old.apply(first)
        let displayed = try XCTUnwrap(model.button)
        model.rename("Changed")
        model.rename("Ginger")
        await model.apply(displayed)
        let current = try XCTUnwrap(model.button)
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
        XCTAssertNil(model.button)
        XCTAssertTrue(lab.store.selectChat(lab.source.main))
        await model.apply(current)
        XCTAssertEqual(model.state, .stale)
        let dismissed = lab.prepare()
        let ticket = try XCTUnwrap(dismissed.button)
        dismissed.close()
        await dismissed.apply(ticket)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testLostResponseAfterDismissalRetriesOnlyExactPendingBytes() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.rename("Café")
        let initial = try XCTUnwrap(model.button)
        await model.apply(initial)
        model.close()
        lab.main.operations.access = nil
        XCTAssertNil(model.button)
        lab.main.renewAccess()
        lab.main.operations.retryable = true
        try lab.roster(revision: 9, reason: .full)
        let reopened = try XCTUnwrap(lab.flow.resumePending(on: lab.source.main))
        let retry = try XCTUnwrap(reopened.button)
        XCTAssertTrue(retry.retry)
        XCTAssertEqual(retry.operation, initial.operation)
        XCTAssertNotEqual(retry.access, initial.access)
        reopened.rename("Another")
        XCTAssertEqual(reopened.name, "Café")
        lab.main.operations.pending = try AssistantOperation(operationID: initial.operation.operationID,
            computer: lab.main.key, target: lab.main.identity, revision: 5,
            action: .create(name: "Cafe\u{301}", character: .ginger, choice: nil))
        XCTAssertNil(reopened.button)
        await reopened.apply(retry)
        XCTAssertTrue(lab.main.retries.isEmpty)
        lab.main.operations.pending = initial.operation
        lab.main.renewAccess()
        await reopened.apply(retry)
        XCTAssertTrue(lab.main.retries.isEmpty)
        let current = try XCTUnwrap(reopened.button)
        await reopened.apply(current)
        await reopened.apply(current)
        XCTAssertEqual(lab.main.retries, [initial.operation.operationID])
        XCTAssertEqual(lab.main.submissions, [initial.operation])
    }

    @MainActor
    func testReopenedRequestCannotTransferNavigationToReplacementMain() async throws {
        let lab = try Lab()
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
        let (model, operation) = try await lab.submit()
        model.close()
        lab.main.generation += 1
        lab.main.onChange?()
        XCTAssertNil(lab.flow.resumePending(on: lab.source.main))
        let replacement = try XCTUnwrap(lab.store.captureChat(lab.main.id))
        let reopened = try XCTUnwrap(lab.flow.resumePending(on: replacement))
        try lab.settle(operation, as: lab.child)
        try lab.roster(revision: 6, member: lab.child)
        let completion = try XCTUnwrap(reopened.takeCompletion())
        let selection = lab.store.selection
        let progress = await completion.advance()
        XCTAssertEqual(progress, .stale)
        XCTAssertEqual(lab.store.selection, selection)
    }

    @MainActor
    func testSelectedChatEpochAndScopedAccountsCannotFollowReplacement() async throws {
        let lab = try Lab()
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
        let model = lab.prepare()
        let displayed = try XCTUnwrap(model.button)
        lab.extra.renewAccess(epoch: 2)
        XCTAssertNil(model.button)
        await model.apply(displayed)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        let editor = lab.prepare()
        editor.chooseAI()
        let page = try XCTUnwrap(editor.picker)
        lab.main.renewAccess()
        XCTAssertNil(editor.accounts(from: page))
        let fresh = lab.prepare()
        fresh.chooseAI()
        let current = try XCTUnwrap(fresh.picker)
        let scope = try XCTUnwrap(fresh.accounts(from: current))
        XCTAssertEqual(scope.source, lab.source.main)
        XCTAssertEqual(scope.access, lab.main.operations.access)
        XCTAssertNil(fresh.accounts(from: current))
        XCTAssertNil(fresh.button)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
    }

    @MainActor
    func testRestartRecoversJournalEvenWhenChoiceAndRevisionHaveMoved() async throws {
        let lab = try Lab()
        let owner = try XCTUnwrap(lab.main.operations.access?.owner)
        let choice = try AssistantOperation.Choice(basis: String(repeating: "b", count: 64),
            selection: PickerSelection(provider: "chatgpt", model: "large", effort: .max))
        let operation = try AssistantOperation(operationID: "previous", computer: lab.main.key,
            target: lab.main.identity, revision: 3, action: .create(name: "New", character: .hugo, choice: choice))
        var saved = AssistantJournal(owner: owner)
        saved.pending = operation
        saved.attempts = ["ao.00000000-0000-0000-0000-000000000001"]
        var desk = AssistantDesk()
        desk.restore(try AssistantJournal(owner: owner, encoded: saved.encoded()))
        lab.main.operations.pending = desk.report.pending
        let model = lab.prepare()
        XCTAssertEqual(model.name, "New")
        XCTAssertEqual(model.character, .hugo)
        XCTAssertNil(model.button)
        lab.main.operations.retryable = true
        lab.main.operations.picker = nil
        XCTAssertNil(model.button)
        lab.main.operations.picker = try lab.main.snapshot()
        let retry = try XCTUnwrap(model.button)
        XCTAssertTrue(retry.retry)
        XCTAssertEqual(retry.operation, operation)
        await model.apply(retry)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertEqual(lab.main.retries, ["previous"])
        try lab.settle(operation, as: lab.child)
        let result = try XCTUnwrap(model.takeCompletion())
        try lab.roster(revision: 6, member: lab.child)
        let progress = await result.advance()
        XCTAssertEqual(progress, .stale)
        XCTAssertEqual(lab.store.target, lab.source.main)
    }

    @MainActor
    func testMissingReceiptOrMatchingNameDoesNotSettleCreation() async throws {
        let lab = try Lab()
        let (model, operation) = try await lab.submit()
        lab.main.operations.pending = nil
        try lab.roster(revision: 6, member: lab.child)
        XCTAssertEqual(model.state, .unconfirmed)
        XCTAssertNil(model.takeCompletion())
        XCTAssertNil(model.button)
        model.close()
        let reopened = lab.flow.prepare(.init(main: lab.source.main, revision: "6"))
        XCTAssertNil(reopened.button)
        XCTAssertEqual(reopened.state, .unconfirmed)
        let other = try AssistantOperation(operationID: "other", computer: lab.main.key,
            target: lab.main.identity, revision: 5, action: operation.action)
        try lab.settle(other, as: lab.child)
        XCTAssertNil(reopened.takeCompletion())
        let foreign = try AssistantIdentity(id: "default", generation: "third", key: lab.extra.key)
        let wrong = try AssistantOperation(operationID: operation.operationID, computer: lab.extra.key,
            target: foreign, revision: 5, action: operation.action)
        let resolved = try AssistantIdentity(id: "new", generation: "second", key: nil)
        try lab.settle(wrong, as: resolved)
        XCTAssertEqual(reopened.state, .unconfirmed)
        XCTAssertNil(reopened.takeCompletion())
        try lab.settle(operation, as: lab.child)
        lab.main.renewAccess(epoch: 2)
        XCTAssertNil(reopened.takeCompletion())
        XCTAssertEqual(lab.main.submissions.count, 1)
    }

    /// The computer couldn't say whether it was created. The next visit
    /// starts anew, also after something else was changed.
    @MainActor
    func testAnUncertainCreationIsNotConfirmedAndDoesNotStopTheNextOne() async throws {
        for later in [false, true] {
            let lab = try Lab()
            let (model, operation) = try await lab.submit()
            lab.main.renewAccess()
            lab.main.operations.pending = nil
            lab.main.operations.unsure = operation
            lab.main.onChange?()
            XCTAssertEqual(model.state, .unconfirmed)
            XCTAssertNil(model.button)
            XCTAssertNil(model.takeCompletion())
            model.close()
            if later {
                let other = try AssistantOperation(operationID: "other", computer: lab.main.key, target: lab.main.identity,
                                                   revision: 5, action: .edit(name: "Other", character: nil))
                lab.main.operations.unsure = nil
                lab.main.operations.receipt = try AssistantOperationResult(for: other, code: .nameTaken)
                lab.main.onChange?()
            }
            let next = lab.prepare()
            XCTAssertFalse(next.hasRequest)
            XCTAssertEqual(next.state, .editing)
            XCTAssertEqual(next.button?.retry, false)
            XCTAssertEqual(lab.main.submissions, [operation])
        }
    }

    @MainActor
    func testAppliedResultCannotClaimAnAlreadyReservedGeneration() async throws {
        let lab = try Lab()
        try lab.roster(member: lab.child)
        let (model, operation) = try await lab.submit()
        let reused = try AssistantIdentity(id: "different", generation: lab.child.generation, key: nil)
        try lab.settle(operation, as: reused)
        XCTAssertEqual(model.state, .unconfirmed)
        XCTAssertNil(model.takeCompletion())
        XCTAssertNil(model.button)
    }

    @MainActor
    func testRefusalAndAuthenticatedFailureNeverEnableReplacementApply() async throws {
        let lab = try Lab()
        lab.main.accepts = false
        let model = lab.prepare()
        let displayed = try XCTUnwrap(model.button)
        await model.apply(displayed)
        XCTAssertEqual(model.state, .unconfirmed)
        XCTAssertNil(model.button)
        XCTAssertNil(model.takeCompletion())
        XCTAssertTrue(lab.main.submissions.isEmpty)
        for code in [AssistantOperationResult.Code.stale, .failed, .nameTaken, .expired] {
            let attempt = try Lab()
            let (page, operation) = try await attempt.submit()
            attempt.main.operations.pending = nil
            attempt.main.operations.receipt = try AssistantOperationResult(for: operation, code: code)
            XCTAssertEqual(page.state, .rejected(code))
            XCTAssertNil(page.button)
            XCTAssertNil(page.takeCompletion())
            XCTAssertEqual(attempt.main.submissions.count, 1)
        }
    }

    @MainActor
    func testExactAppliedReceiptBeforeKeyWaitsForActiveMatchingChat() async throws {
        let lab = try Lab()
        lab.extra.state = .disconnected
        lab.extra.onChange?()
        let (model, operation) = try await lab.submit()
        let pending = try AssistantIdentity(id: lab.child.id, generation: lab.child.generation, key: nil)
        try lab.settle(operation, as: pending)
        lab.main.operations.directory = nil
        lab.main.operations.picker = nil
        XCTAssertEqual(model.state, .created)
        let result = try XCTUnwrap(model.takeCompletion())
        XCTAssertNil(model.takeCompletion())
        model.close()
        XCTAssertEqual(result.identity, pending)
        XCTAssertEqual(result.computer, lab.main.key)
        XCTAssertEqual(result.operationID, operation.operationID)
        XCTAssertEqual(result.revision, 6)
        try lab.roster(revision: 6, member: pending)
        let unknown = await result.advance(enrollIfNeeded: true)
        XCTAssertEqual(unknown, .waiting)
        try lab.roster(revision: 7, member: lab.child)
        let archived = await result.advance()
        XCTAssertEqual(archived, .waiting)
        lab.extra.state = .connecting
        lab.extra.onChange?()
        let connecting = await result.advance()
        XCTAssertEqual(connecting, .waiting)
        XCTAssertEqual(lab.store.target, lab.source.main)
        lab.extra.state = .idle
        lab.extra.onChange?()
        let ready = await result.advance()
        XCTAssertEqual(ready, .opened)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
        XCTAssertTrue(lab.store.selectChat(lab.source.main))
        _ = await result.advance()
        XCTAssertEqual(lab.store.target, lab.source.main)
    }

    /// Also while the new assistant is still asked for its AI choices, or
    /// when they never come.
    @MainActor
    func testTheNewChatOpensWithoutItsAIChoices() async throws {
        for asking in [true, false] {
            let lab = try Lab()
            let (model, operation) = try await lab.submit()
            try lab.settle(operation, as: lab.child)
            let result = try XCTUnwrap(model.takeCompletion())
            try lab.roster(revision: 6, member: lab.child)
            lab.extra.operations.picker = nil
            lab.extra.operations.refreshing = asking
            lab.extra.onChange?()
            let progress = await result.advance()
            XCTAssertEqual(progress, .opened)
            XCTAssertEqual(lab.store.currentID, lab.extra.id)
        }
    }

    @MainActor
    func testHandoffRejectsReplacementGenerationKeyComputerOrChangedSelection() async throws {
        for change in 0...5 {
            let lab = try Lab()
            let (model, operation) = try await lab.submit()
            try lab.settle(operation, as: lab.child)
            let result = try XCTUnwrap(model.takeCompletion())
            try lab.roster(revision: 6, member: lab.child)
            switch change {
            case 0:
                try lab.roster(revision: 7, member: AssistantIdentity(id: lab.child.id,
                    generation: "later", key: lab.child.key))
            case 1:
                let key = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
                try lab.roster(revision: 7, member: AssistantIdentity(id: lab.child.id,
                    generation: lab.child.generation, key: key))
            case 2:
                XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
                XCTAssertTrue(lab.store.selectChat(lab.source.main))
            case 3: lab.main.renewAccess(epoch: 2)
            case 4: lab.extra.operations.picker = try lab.extra.snapshot()
            default:
                let key = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
                let context = try PickerBasis(computer: key, target: lab.child, basis: String(repeating: "a", count: 64))
                lab.extra.operations.picker = try PickerSnapshot(context: context, providers: [], active: nil)
            }
            let progress = await result.advance(enrollIfNeeded: true)
            XCTAssertEqual(progress, .stale)
            XCTAssertEqual(lab.store.target, lab.source.main)
        }
    }
}

final class NewAssistantActivityTests: XCTestCase {
    private typealias Lab = NewAssistantTests.Lab
    private typealias Entry = ComputerDirectory.Entry

    @MainActor
    private func publish(_ lab: Lab, _ entries: [Entry], name: String = "Desktop") throws {
        lab.main.operations.directory = try ComputerDirectory(computer: lab.main.key, revision: 5,
                                                               name: name, reason: nil, entries: entries)
        lab.main.onChange?()
    }

    @MainActor
    private func checkWrites(_ lab: Lab, _ expected: [AssistantOperation], _ detail: String = "") {
        XCTAssertEqual(lab.main.submissions.map(\.json), expected.map(\.json), detail)
        XCTAssertTrue(lab.extra.submissions.isEmpty, detail)
        XCTAssertTrue(lab.extra.queries.isEmpty, detail)
        for link in [lab.main, lab.extra] {
            XCTAssertTrue(link.retries.isEmpty, detail)
            XCTAssertEqual(link.refreshes, 0, detail)
        }
    }

    @MainActor
    private func checkRefusal(_ lab: Lab, _ model: NewAssistantModel, _ displayed: NewAssistantModel.Apply,
                              _ detail: String) async {
        XCTAssertNil(model.button, detail)
        await model.apply(displayed)
        XCTAssertFalse(model.hasRequest, detail)
        checkWrites(lab, [], detail)
    }

    @MainActor
    private func checkTyping(from before: ComputerDirectory.State, to after: ComputerDirectory.State) async throws {
        let lab = try Lab()
        lab.main.state = before == .working ? .working(step: "", since: .distantPast) : .idle
        try lab.roster(mainState: before)
        let model = lab.prepare()
        let first = try XCTUnwrap(model.button)
        model.select(.mango)
        model.rename("Cafe\u{301}")
        let inherited = try XCTUnwrap(model.button)
        model.chooseAI()
        let page = try XCTUnwrap(model.picker)
        let draft = AIChoiceDraft(context: page.context)
        draft.visible = true
        draft.selectModel("large")
        let choice = try XCTUnwrap(draft.candidate(in: lab.store))
        model.accept(try XCTUnwrap(draft.chooseForCreation(choice, in: lab.store)), from: page)
        let displayed = try XCTUnwrap(model.button)
        XCTAssertEqual(displayed.operation.operationID, first.operation.operationID)
        XCTAssertEqual(displayed.operation.action, .create(name: "Cafe\u{301}", character: .mango, choice: choice))

        lab.main.state = after == .working ? .working(step: "", since: .distantPast) : .idle
        try lab.roster(mainState: after)
        XCTAssertEqual(model.state, .editing)
        XCTAssertTrue(model.name.utf8.elementsEqual("Cafe\u{301}".utf8))
        XCTAssertEqual(model.character, .mango)
        XCTAssertEqual(model.choice?.choice, choice)
        XCTAssertEqual(model.button, displayed)
        XCTAssertEqual(model.button?.operation.json, displayed.operation.json)
        await model.apply(first)
        await model.apply(inherited)
        checkWrites(lab, [])
        await model.apply(displayed)
        await model.apply(displayed)
        XCTAssertEqual(model.state, .waiting)
        XCTAssertNil(model.button)
        XCTAssertEqual(lab.main.operations.pending?.json, displayed.operation.json)
        checkWrites(lab, [displayed.operation])
    }

    @MainActor
    func testFreeToWorkingKeepsEditsChoiceAndDisplayedApply() async throws {
        try await checkTyping(from: .free, to: .working)
    }

    @MainActor
    func testWorkingToFreeKeepsEditsChoiceAndDisplayedApply() async throws {
        try await checkTyping(from: .working, to: .free)
    }

    @MainActor
    func testSiblingActivityKeepsInheritedChoiceOnMainWhileSiblingSelected() async throws {
        let lab = try Lab()
        XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
        let main = try Entry(identity: lab.main.identity, character: .bree, name: "Primary", state: .working)
        let other = try AssistantIdentity(id: "other", generation: "third", key: nil)
        let off = try Entry(identity: other, character: .hugo, name: "Hugo", state: .off)
        let free = try Entry(identity: lab.child, character: .ginger, name: "Ginger", state: .free)
        let working = try Entry(identity: lab.child, character: .ginger, name: "Ginger", state: .working)
        try publish(lab, [main, free, off])
        let model = lab.prepare()
        model.rename("Pro")
        let partial = try XCTUnwrap(model.button)
        try publish(lab, [main, working, off])
        XCTAssertEqual(model.button, partial)
        model.rename("Project")
        let displayed = try XCTUnwrap(model.button)
        XCTAssertEqual(displayed.operation.operationID, partial.operation.operationID)
        XCTAssertEqual(displayed.operation.action, .create(name: "Project", character: .tofu, choice: nil))
        XCTAssertEqual(displayed.operation.target, lab.main.identity)
        XCTAssertEqual(displayed.access, lab.main.operations.access)
        try publish(lab, [main, free, off])
        XCTAssertEqual(model.button, displayed)
        try publish(lab, [main, working, off])
        XCTAssertEqual(model.button, displayed)
        await model.apply(partial)
        checkWrites(lab, [])
        await model.apply(displayed)
        checkWrites(lab, [displayed.operation])
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
    }

    @MainActor
    func testSameRevisionRejectsKeyGenerationMembershipAndOrderChanges() async throws {
        let lab = try Lab()
        let main = try Entry(identity: lab.main.identity, character: .bree, name: "Primary", state: .free)
        let busy = try Entry(identity: lab.main.identity, character: .bree, name: "Primary", state: .working)
        let other = try AssistantIdentity(id: "other", generation: "third", key: nil)
        let last = try Entry(identity: other, character: .tofu, name: "Tofu", state: .free)
        let key = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        func row(_ identity: AssistantIdentity) throws -> Entry {
            try Entry(identity: identity, character: .ginger, name: "Ginger", state: .free)
        }
        let child = try row(lab.child)
        let unkeyed = try row(AssistantIdentity(id: "new", generation: "second", key: nil))
        let replacements: [(String, [Entry])] = try [
            ("key", [row(AssistantIdentity(id: "new", generation: "second", key: key)), last]),
            ("missing key", [unkeyed, last]),
            ("generation", [row(AssistantIdentity(id: "new", generation: "later", key: lab.child.key)), last]),
            ("id", [row(AssistantIdentity(id: "another", generation: "second", key: lab.child.key)), last]),
            ("order", [last, child]),
            ("removed", [child]),
            ("character", [Entry(identity: lab.child, character: .hugo, name: "Ginger", state: .free), last])
        ]
        for (detail, siblings) in replacements {
            try publish(lab, [main, child, last])
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            try publish(lab, [busy] + siblings)
            XCTAssertEqual(model.state, .stale, detail)
            await checkRefusal(lab, model, displayed, detail)
        }
        for original in [[main, unkeyed, last], [main, child]] {
            try publish(lab, original)
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            try publish(lab, [busy, child, last])
            await checkRefusal(lab, model, displayed, "added key or member")
        }
    }

    @MainActor
    func testComputerMainAndSiblingNamesMustMatchByteForByte() async throws {
        let lab = try Lab()
        let original = ["Café", "René", "Thé"]
        for (index, replacement) in ["Cafe\u{301}", "Rene\u{301}", "The\u{301}"].enumerated() {
            let main = try Entry(identity: lab.main.identity, character: .bree, name: original[1], state: .free)
            let child = try Entry(identity: lab.child, character: .ginger, name: original[2], state: .free)
            try publish(lab, [main, child], name: original[0])
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            var changed = original
            changed[index] = replacement
            try publish(lab, [
                Entry(identity: lab.main.identity, character: .bree, name: changed[1], state: .working),
                Entry(identity: lab.child, character: .ginger, name: changed[2], state: .free)
            ], name: changed[0])
            XCTAssertEqual(model.state, .stale)
            await checkRefusal(lab, model, displayed, "label \(index)")
        }
    }

    @MainActor
    func testOffAndUnknownAreNeverActivityTransitions() async throws {
        for state in [ComputerDirectory.State.off, .unknown] {
            let lab = try Lab()
            try lab.roster(member: lab.child)
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            try lab.roster(member: lab.child, mainState: state)
            await checkRefusal(lab, model, displayed, "main \(state)")

            let main = try Entry(identity: lab.main.identity, character: .bree, name: "Primary", state: .working)
            let child = try Entry(identity: lab.child, character: .ginger, name: "Ginger", state: state)
            try publish(lab, [main, child])
            let reverse = lab.prepare()
            let saved = try XCTUnwrap(reverse.button)
            try lab.roster(member: lab.child)
            await checkRefusal(lab, reverse, saved, "sibling from \(state)")
            let forward = lab.prepare()
            let current = try XCTUnwrap(forward.button)
            try publish(lab, [main, child])
            await checkRefusal(lab, forward, current, "sibling to \(state)")
        }
    }

    @MainActor
    func testActivityCannotOverrideCapabilityRevisionOrComputer() async throws {
        let lab = try Lab()
        for reason in [ComputerDirectory.Block.busy, .unavailable, .updateHost, .full] {
            try lab.roster()
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            try lab.roster(reason: reason, mainState: .working)
            await checkRefusal(lab, model, displayed, reason.rawValue)
        }
        try lab.roster()
        let model = lab.prepare()
        let displayed = try XCTUnwrap(model.button)
        try lab.roster(revision: 6, mainState: .working)
        await checkRefusal(lab, model, displayed, "revision")
        let foreign = try AssistantIdentity(id: "default", generation: "first", key: lab.extra.key)
        let row = try Entry(identity: foreign, character: .bree, name: "Primary", state: .working)
        lab.main.operations.directory = try ComputerDirectory(computer: lab.extra.key, revision: 5,
                                                               name: "Desktop", reason: nil, entries: [row])
        await checkRefusal(lab, model, displayed, "other computer")
    }

    @MainActor
    func testActivityCannotRenewAccessOwnerSessionOrPickerEpoch() async throws {
        enum Change: CaseIterable { case access, owner, lostAccess, session, wipe, generation, picker, enrollment, pending }
        for change in Change.allCases {
            let lab = try Lab()
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            try lab.roster(mainState: .working)
            switch change {
            case .access: lab.main.renewAccess()
            case .owner: lab.main.renewAccess(epoch: 2)
            case .lostAccess: lab.main.operations.access = nil
            case .session: lab.main.generation += 1
            case .wipe: lab.main.scope.wipe += 1
            case .generation:
                let replaced = try AssistantIdentity(id: "default", generation: "later", key: lab.main.key)
                try publish(lab, [Entry(identity: replaced, character: .bree, name: "Primary", state: .working)])
                lab.main.operations.picker = try lab.main.snapshot(target: replaced)
            case .picker: lab.main.operations.picker = try lab.main.snapshot(basis: "b")
            case .enrollment: lab.main.operations.enrolling = lab.child
            case .pending:
                lab.main.operations.pending = try AssistantOperation(operationID: "different", computer: lab.main.key,
                    target: lab.main.identity, revision: 5, action: .create(name: "Other", character: .ginger, choice: nil))
            }
            lab.main.onChange?()
            await checkRefusal(lab, model, displayed, String(describing: change))
        }
    }

    @MainActor
    func testActivityCannotOverrideDisconnectionOrLossOfReachability() async throws {
        for state in [AssistantState.disconnected, .connecting, .offline(since: .distantPast)] {
            let lab = try Lab()
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            lab.main.state = state
            try lab.roster(mainState: .working)
            await checkRefusal(lab, model, displayed, String(describing: state))
        }
    }

    @MainActor
    func testActivityCannotReviveRecordingChangedChatOrClosedForm() async throws {
        enum Change: CaseIterable { case recording, selectedOwner, selection, closed, replaced }
        for change in Change.allCases {
            let lab = try Lab()
            XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
            let model = lab.prepare()
            let displayed = try XCTUnwrap(model.button)
            switch change {
            case .recording: lab.extra.recording = true
            case .selectedOwner: lab.extra.renewAccess(epoch: 2)
            case .selection:
                XCTAssertTrue(lab.store.selectChat(lab.source.main))
                XCTAssertTrue(lab.store.selectChat(lab.store.captureChat(lab.extra.id)))
            case .closed: model.close()
            case .replaced: _ = lab.prepare()
            }
            try lab.roster(mainState: .working)
            await checkRefusal(lab, model, displayed, String(describing: change))
            XCTAssertEqual(lab.store.currentID, lab.extra.id)
        }
    }

    @MainActor
    func testPickerLabelBytesMustMatchEvenWithSameBasis() async throws {
        let lab = try Lab()
        let basis = try XCTUnwrap(lab.main.operations.picker?.context)
        func snapshot(_ label: String) throws -> PickerSnapshot {
            let model = try PickerModel(id: "small", label: label, efforts: [.xhigh], defaultEffort: .xhigh)
            let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: "small",
                                              effort: .xhigh, models: [model])
            return try PickerSnapshot(context: basis, providers: [provider], active: provider.id)
        }
        lab.main.operations.picker = try snapshot("Café")
        let model = lab.prepare()
        let displayed = try XCTUnwrap(model.button)
        lab.main.operations.picker = try snapshot("Cafe\u{301}")
        try lab.roster(mainState: .working)
        await checkRefusal(lab, model, displayed, "picker label")
    }

    @MainActor
    func testActivityCannotSubstituteEquivalentHostLabelBytes() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.chooseAI()
        let page = try XCTUnwrap(model.picker)
        let draft = AIChoiceDraft(context: page.context)
        draft.visible = true
        draft.selectProvider("openrouter")
        let lookup = try XCTUnwrap(draft.lookup)
        await draft.ask(lookup, in: lab.store)
        let row = lab.main.providers[1].models[0]
        func hosts(_ name: String) throws -> PickerHosts {
            try PickerHosts(query: lookup.query, model: row, rows: [.init(slug: "one", name: name, degraded: false)])
        }
        lab.main.finish(try hosts("Café"))
        draft.observe(lab.main.operations)
        let choice = try XCTUnwrap(draft.candidate(in: lab.store))
        model.accept(try XCTUnwrap(draft.chooseForCreation(choice, in: lab.store)), from: page)
        let displayed = try XCTUnwrap(model.button)
        try lab.roster(mainState: .working)
        XCTAssertEqual(model.button, displayed)
        lab.main.finish(try hosts("Cafe\u{301}"))
        await checkRefusal(lab, model, displayed, "host label")
        XCTAssertEqual(lab.main.queries, [lookup.query])
    }

    @MainActor
    func testActivityCannotReleaseAnUnconfirmedReservationOrReplaceItsPayload() async throws {
        let lab = try Lab()
        let model = lab.prepare()
        model.rename("Café")
        let displayed = try XCTUnwrap(model.button)
        await model.apply(displayed)
        model.close()
        lab.main.operations.pending = nil
        try lab.roster(mainState: .working)
        let reopened = lab.prepare()
        XCTAssertTrue(reopened.hasRequest)
        XCTAssertEqual(reopened.state, .unconfirmed)
        XCTAssertNil(reopened.button)
        await reopened.apply(displayed)
        lab.main.operations.pending = displayed.operation
        lab.main.operations.retryable = true
        let retry = try XCTUnwrap(reopened.button)
        XCTAssertTrue(retry.retry)
        XCTAssertEqual(retry.operation.json, displayed.operation.json)
        lab.main.operations.pending = try AssistantOperation(operationID: displayed.operation.operationID,
            computer: lab.main.key, target: lab.main.identity, revision: 5,
            action: .create(name: "Cafe\u{301}", character: .ginger, choice: nil))
        try lab.roster(mainState: .free)
        XCTAssertNil(reopened.button)
        await reopened.apply(retry)
        checkWrites(lab, [displayed.operation])
    }
}
