import BrigliaLink
import XCTest

final class AssistantSettingsPresentationTests: XCTestCase {
    @MainActor
    private final class Check: AssistantOwnerCheck {
        var cancelled = false
        private var reply: (@MainActor @Sendable (Bool) -> Void)?

        func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
            XCTAssertNil(reply)
            reply = completion
        }

        func cancel() { cancelled = true }
        // A system reply can arrive after cancellation.
        func finish(_ success: Bool) { reply?(success) }
    }

    @MainActor
    private final class Lab {
        let main: AIChoiceLink
        let extra: AIChoiceLink
        let member: AssistantIdentity
        let store: AppStore
        let ui: ChatPresentation
        var checks: [Check] = []
        var flowCount = 0
        weak var flow: AssistantSettingsFlow?

        init(ui: ChatPresentation? = nil) throws {
            self.ui = ui ?? ChatPresentation()
            let main = try AIChoiceLink()
            let extra = try AIChoiceLink(extra: true)
            self.main = main
            self.extra = extra
            member = try AssistantIdentity(id: "notes", generation: "second", key: extra.key)
            extra.operations.picker = try extra.snapshot(target: member)
            let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(extra.key)] },
                open: { slot in .init(link: slot == .legacy ? main : extra) },
                association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
            let gate = ScannerConsent()
            let router = AssistantLinkRouter(factory: factory, now: { 100 }, consent: gate.consume,
                                             scanner: gate, schedule: { _ in })
            store = AppStore(link: router, isLive: true, scannerConsent: gate)
            try roster()
            select(extra)
        }

        /// `third`: an assistant without a chat on this phone.
        func roster(revision: Int64 = 8, name: String = "Café", missing: Bool = false,
                    state: ComputerDirectory.State = .working, third: AssistantIdentity? = nil) throws {
            var rows = [try ComputerDirectory.Entry(identity: main.identity, character: .ginger,
                                                     name: "Primary", state: .free)]
            if !missing {
                rows.append(try .init(identity: member, character: .tofu, name: name, state: state))
            }
            if let third {
                rows.append(try .init(identity: third, character: .hugo, name: "Third",
                                      state: third.key == nil ? .failed : .free))
            }
            main.operations.directory = try ComputerDirectory(computer: main.key, revision: revision,
                name: "Station", reason: nil, entries: rows)
            main.onChange?()
        }

        func select(_ link: AIChoiceLink) {
            XCTAssertTrue(store.selectChat(store.captureChat(link.id)))
        }

        func settings(_ name: String? = nil) throws -> ChatPresentation.Page {
            ui.open(.settings(name), from: ChatOrigin(store), in: store)
            return try XCTUnwrap(ui.page)
        }

        func action(_ page: ChatPresentation.Page) throws -> ChatPresentation.AssistantAction {
            try XCTUnwrap(ui.assistantAction(from: page, in: store))
        }

        func tap(_ action: ChatPresentation.AssistantAction, _ page: ChatPresentation.Page) -> Bool {
            ui.editAssistant(action, from: page, in: store, makeFlow: makeFlow)
        }

        func makeFlow(_ store: AppStore) -> AssistantSettingsFlow {
            flowCount += 1
            let flow = AssistantSettingsFlow(store: store) { [weak self] in
                let check = Check()
                self?.checks.append(check)
                return check
            }
            self.flow = flow
            return flow
        }

        func open(_ page: ChatPresentation.Page) throws -> AssistantSettingsModel {
            let displayed = try action(page)
            XCTAssertTrue(tap(displayed, page))
            let model = try XCTUnwrap(ui.editor)
            XCTAssertEqual(model.scope, displayed.scope)
            XCTAssertTrue(ui.ownsEditor(model, from: page, in: store))
            return model
        }

        func start(_ model: AssistantSettingsModel) throws -> Check {
            model.reviewDeletion(try XCTUnwrap(model.reviewButton))
            model.authenticate(try XCTUnwrap(model.verificationButton))
            XCTAssertEqual(model.state, .authenticating)
            return try XCTUnwrap(checks.last)
        }

        func submit(_ model: AssistantSettingsModel) async throws -> AssistantOperation {
            try start(model).finish(true)
            let final = try XCTUnwrap(model.applyButton)
            XCTAssertEqual(final.operation.action, .delete(confirmedName: "Café"))
            await model.apply(final)
            XCTAssertEqual(main.submissions, [final.operation])
            XCTAssertTrue(extra.submissions.isEmpty)
            return final.operation
        }

        func settle(_ operation: AssistantOperation, code: AssistantOperationResult.Code = .applied) throws {
            main.renewAccess()
            main.operations.pending = nil
            main.operations.receipt = try AssistantOperationResult(for: operation, code: code,
                                                                  revision: code == .applied ? 9 : nil)
            main.operations.directory = nil
            main.operations.picker = nil
            main.onChange?()
        }
    }

    @MainActor
    func testMainEditsAuthenticatedNameAndCharacterWithoutDeleteOrLocalRename() async throws {
        let lab = try Lab()
        lab.select(lab.main)
        let page = try lab.settings()
        let model = try lab.open(page)
        XCTAssertTrue(model.isMain)
        XCTAssertEqual(model.name, "Primary")
        XCTAssertEqual(model.character, .ginger)
        XCTAssertEqual(model.scope.computerLabel, "Station")
        XCTAssertNil(model.reviewButton)
        XCTAssertFalse(lab.store.namesAreEditable)
        model.rename("Library ")  // as an iPhone keyboard leaves it
        model.select(.verdi)
        let button = try XCTUnwrap(model.applyButton)
        await model.apply(button)
        await model.apply(button)
        XCTAssertEqual(button.operation.target, lab.main.identity)
        XCTAssertEqual(button.operation.action, .edit(name: "Library", character: .verdi))
        XCTAssertEqual(lab.main.submissions, [button.operation])
        XCTAssertEqual(lab.store.current?.name, "Same")
        XCTAssertTrue(lab.checks.isEmpty)
        try lab.settle(button.operation)
        lab.ui.reconcile(in: lab.store)
        let reply = try XCTUnwrap(model.takeCompletion())
        XCTAssertTrue(lab.ui.applied(reply, editor: model, from: page, in: lab.store))
        XCTAssertNil(lab.ui.editor)
        XCTAssertEqual(lab.ui.page?.id, page.id)
    }

    @MainActor
    func testSampleRenameLegacyAndKeptChatHaveNoManagementEntry() throws {
        let sample = AppStore(link: try AIChoiceLink())
        let ui = ChatPresentation()
        ui.open(.settings(nil), from: ChatOrigin(sample), in: sample)
        XCTAssertTrue(sample.namesAreEditable)
        XCTAssertNil(ui.assistantAction(from: try XCTUnwrap(ui.page), in: sample))
        XCTAssertTrue(sample.rename(sample.target, to: "Sample"))
        for change in 0...3 {
            let lab = try Lab()
            switch change {
            case 0: lab.main.operations.directory = nil
            case 1: lab.main.state = .offline(since: .distantPast)
            case 2: lab.main.operations.access = nil
            default: lab.main.operations.picker = lab.extra.operations.picker
            }
            lab.extra.onChange?()
            let page = try lab.settings()
            XCTAssertTrue(lab.ui.visible(page, in: lab.store))
            XCTAssertNil(lab.ui.assistantAction(from: page, in: lab.store))
            XCTAssertFalse(lab.store.namesAreEditable)
            XCTAssertFalse(lab.store.rename(lab.store.target, to: "Sample"))
            XCTAssertEqual(lab.store.currentID, lab.extra.id)
        }
    }

    @MainActor
    func testSettingsOfAnAssistantThatIsOffOfferTheEntry() throws {
        let lab = try Lab()
        lab.extra.state = .offline(since: .distantPast)
        lab.extra.operations = .init()
        try lab.roster(state: .off)
        let page = try lab.settings()
        let model = try lab.open(page)
        XCTAssertFalse(model.isMain)
        XCTAssertNotNil(model.reviewButton)
    }

    /// "Edit" stays in Settings and says why it can't be used.
    @MainActor
    func testSettingsSayWhyTheAssistantCannotBeEdited() throws {
        func why(_ change: @MainActor (Lab) throws -> Void) throws -> AssistantObstacle? {
            let lab = try Lab()
            let page = try lab.settings()
            _ = try lab.action(page)
            XCTAssertNil(lab.ui.assistantObstacle(from: page, in: lab.store))
            try change(lab)
            lab.main.onChange?()
            lab.extra.onChange?()
            XCTAssertNil(lab.ui.assistantAction(from: page, in: lab.store))
            return lab.ui.assistantObstacle(from: page, in: lab.store)
        }
        XCTAssertEqual(try why { $0.main.state = .offline(since: .distantPast) }, .unreachable("Primary"))
        for (refreshing, expected) in [(false, AssistantObstacle.waiting), (true, .loading)] {
            XCTAssertEqual(try why {
                $0.main.operations.known = $0.main.operations.directory
                $0.main.operations.directory = nil
                $0.main.operations.refreshing = refreshing
            }, expected)
        }
        XCTAssertEqual(try why {
            $0.main.operations.known = $0.main.operations.directory
            $0.main.operations.directory = nil
            $0.main.version = "0.2.86"
        }, .update, "the computer went back to a version without a list")
        XCTAssertNil(try why { $0.main.operations.directory = nil }, "a computer that never sent a list can't be waited for")
        let lab = try Lab()
        lab.select(lab.main)
        let page = try lab.settings()
        lab.main.state = .offline(since: .distantPast)
        lab.main.onChange?()
        XCTAssertEqual(lab.ui.assistantObstacle(from: page, in: lab.store), .offline("Primary"))
        let request = try AssistantOperation(operationID: "edit", computer: lab.main.key, target: lab.main.identity,
                                             revision: 8, action: .edit(name: "Other", character: nil))
        lab.main.operations.receipt = try AssistantOperationResult(for: request, code: .revoked)
        lab.main.onChange?()
        XCTAssertEqual(lab.ui.assistantObstacle(from: page, in: lab.store), .ended(name: "Primary", alone: false))
        lab.select(lab.extra)
        XCTAssertEqual(AssistantObstacle(in: lab.store), .ended(name: "Café", alone: false), "not the settings that are at hand")
    }

    /// One that never started has no chat here. Its settings page opens from
    /// the list beside the chat and is all there is of it.
    @MainActor
    func testAnAssistantWithoutAChatIsEditedAndDeletedFromTheList() async throws {
        for deletes in [false, true] {
            let lab = try Lab()
            let third = try AssistantIdentity(id: "third", generation: "third", key: nil)
            try lab.roster(state: .off, third: third)
            // The chat that is open plays no part in it.
            lab.extra.operations = .init()
            lab.extra.state = .offline(since: .distantPast)
            lab.extra.onChange?()
            let row = try XCTUnwrap(lab.store.assistantPanel.sections.first?.rows.last)
            XCTAssertNil(row.target)
            XCTAssertEqual(row.state, .failed)
            let member = try XCTUnwrap(row.member)
            let origin = ChatOrigin(lab.store)
            let scope = try XCTUnwrap(lab.ui.listedAssistant(member, from: origin, in: lab.store))
            XCTAssertTrue(lab.ui.editAssistant(scope, in: lab.store, makeFlow: lab.makeFlow))
            XCTAssertFalse(lab.ui.editAssistant(scope, in: lab.store, makeFlow: lab.makeFlow))
            let page = try XCTUnwrap(lab.ui.page)
            guard case .assistant(let model) = page.content else { return XCTFail() }
            XCTAssertTrue(lab.ui.editor === model)
            lab.ui.reconcile(in: lab.store)
            XCTAssertTrue(lab.ui.ownsEditor(model, from: page, in: lab.store))
            if deletes {
                try lab.start(model).finish(true)
            } else {
                model.rename("Studio")
            }
            let button = try XCTUnwrap(model.applyButton)
            XCTAssertEqual(button.operation.target, third)
            XCTAssertEqual(button.operation.action, deletes ? .delete(confirmedName: "Third") : .edit(name: "Studio", character: nil))
            await model.apply(button)
            XCTAssertEqual(lab.main.submissions, [button.operation])
            try lab.settle(button.operation)
            lab.ui.reconcile(in: lab.store)
            let reply = try XCTUnwrap(model.takeCompletion())
            XCTAssertTrue(lab.ui.applied(reply, editor: model, from: page, in: lab.store))
            XCTAssertNil(lab.ui.page)
            XCTAssertNil(lab.ui.editor)
            XCTAssertEqual(ChatOrigin(lab.store), origin)
        }
    }

    @MainActor
    func testAnAssistantWithoutAChatIsEditedFromSettings() async throws {
        let lab = try Lab()
        let third = try AssistantIdentity(id: "third", generation: "third", key: nil)
        try lab.roster(third: third)
        let member = try XCTUnwrap(lab.store.assistantPanel.sections.first?.rows.last?.member)
        let page = try lab.settings()
        XCTAssertNil(lab.ui.assistantObstacle(member, from: page, in: lab.store))
        let action = try XCTUnwrap(lab.ui.assistantAction(member, from: page, in: lab.store))
        XCTAssertNotEqual(action, try lab.action(page))
        XCTAssertTrue(lab.tap(action, page))
        let model = try XCTUnwrap(lab.ui.editor)
        XCTAssertEqual(model.name, "Third")
        XCTAssertEqual(model.notStarted, "Third didn't start. Open Briglia on the computer and turn it on again.")
        model.rename("Studio")
        // It starts for the first time meanwhile: what was typed stays.
        let started = try AssistantIdentity(id: "third", generation: "third",
                                            key: LinkPublicKey(hex: String(repeating: "a", count: 64)))
        try lab.roster(revision: 9, third: started)
        lab.ui.reconcile(in: lab.store)
        XCTAssertTrue(lab.ui.editor === model)
        XCTAssertEqual(model.name, "Studio")
        XCTAssertNil(model.notStarted, "it runs now")
        let button = try XCTUnwrap(model.applyButton)
        XCTAssertEqual(button.operation.target, started)
        await model.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
        XCTAssertEqual(lab.ui.page?.id, page.id)
    }

    /// Nothing opens that would close again at once.
    @MainActor
    func testTheListSaysWhyAnAssistantWithoutAChatCannotBeEdited() throws {
        for change in 0...3 {
            let lab = try Lab()
            try lab.roster(third: AssistantIdentity(id: "third", generation: "third", key: nil))
            let member = try XCTUnwrap(lab.store.assistantPanel.sections.first?.rows.last?.member)
            let origin = ChatOrigin(lab.store)
            let scope = try XCTUnwrap(lab.ui.listedAssistant(member, from: origin, in: lab.store))
            let expected: AssistantObstacle
            switch change {
            case 0:
                lab.main.state = .offline(since: .distantPast)
                expected = .unreachable("Primary")
            case 1:
                lab.main.operations.known = lab.main.operations.directory
                lab.main.operations.directory = nil
                lab.main.operations.refreshing = true
                expected = .loading
            case 2:
                let value = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
                lab.main.operations.picker = try lab.main.snapshot(
                    change: .init(operationID: "busy", status: .pending, selection: value))
                expected = .working("Primary")
            default:
                lab.main.renewAccess()
                XCTAssertNotNil(lab.ui.listedAssistant(member, from: origin, in: lab.store))
                XCTAssertFalse(lab.ui.editAssistant(scope, in: lab.store, makeFlow: lab.makeFlow))
                continue
            }
            lab.main.onChange?()
            XCTAssertNil(lab.ui.listedAssistant(member, from: origin, in: lab.store))
            XCTAssertFalse(lab.ui.editAssistant(scope, in: lab.store, makeFlow: lab.makeFlow))
            XCTAssertNil(lab.ui.page)
            XCTAssertEqual(AssistantObstacle(editing: member, in: lab.store), expected)
        }
    }

    @MainActor
    func testRenderedActionRejectsWrongComputerReadingSessionAndReturnToSameChat() throws {
        for change in 0...6 {
            let lab = try Lab()
            let page = try lab.settings()
            let action = try lab.action(page)
            switch change {
            case 0: lab.main.renewAccess()
            case 1: lab.main.renewAccess(epoch: 2)
            case 2: lab.extra.generation += 1
            case 3: lab.select(lab.main); lab.select(lab.extra)
            case 4: try lab.roster(name: "Cafe\u{301}")
            case 5: lab.main.operations.access = lab.extra.operations.access
            default:
                let other = try AssistantIdentity(id: "default", generation: "first", key: lab.extra.key)
                lab.extra.operations.picker = nil
                lab.extra.operations.directory = try ComputerDirectory(computer: lab.extra.key, revision: 8,
                    name: "Station", reason: nil,
                    entries: [.init(identity: other, character: .tofu, name: "Café", state: .free)])
                try lab.roster(missing: true)
                XCTAssertNotEqual(try lab.action(page).scope.main, action.scope.main)
            }
            lab.extra.onChange?()
            XCTAssertFalse(lab.tap(action, page))
            XCTAssertNil(lab.ui.editor)
            XCTAssertEqual(lab.flowCount, 0)
        }
    }

    @MainActor
    func testDuplicateTapStaleCloseAndOldSettingsPageCannotReplaceNewEditor() throws {
        let lab = try Lab()
        let page = try lab.settings()
        let first = try lab.action(page)
        XCTAssertTrue(lab.tap(first, page))
        let old = try XCTUnwrap(lab.ui.editor)
        let check = try lab.start(old)
        XCTAssertFalse(lab.tap(first, page))
        XCTAssertFalse(check.cancelled)
        lab.ui.dismissEditor(old, from: page)
        XCTAssertTrue(check.cancelled)
        XCTAssertNil(lab.ui.assistantAction(from: page, in: lab.store))
        lab.ui.editorDisappeared(old, from: page)
        XCTAssertFalse(lab.tap(first, page))
        let again = try lab.open(page)
        lab.ui.dismissEditor(old, from: page)
        lab.ui.editorDisappeared(old, from: page)
        XCTAssertTrue(lab.ui.editor === again)
        let pending = try lab.start(again)
        lab.ui.dismiss(page)
        XCTAssertTrue(pending.cancelled)
        lab.ui.didDismiss(in: lab.store)
        let next = try lab.settings()
        XCTAssertFalse(lab.tap(first, next))
        let fresh = try lab.open(next)
        lab.ui.dismiss(page)
        lab.ui.invalidateSettings(from: page)
        lab.ui.editorDisappeared(again, from: page)
        check.finish(true)
        pending.finish(true)
        XCTAssertTrue(lab.ui.editor === fresh)
        XCTAssertEqual(fresh.state, .editing)
        XCTAssertNil(fresh.applyButton)
        XCTAssertEqual(lab.flowCount, 1)
    }

    @MainActor
    func testParentNavigationBackgroundAndOwnershipLossCancelOutstandingCheck() throws {
        for change in 0...8 {
            let lab = try Lab()
            let page = try lab.settings()
            let model = try lab.open(page)
            let check = try lab.start(model)
            switch change {
            case 0: lab.ui.settingsNavigation(atRoot: false, from: page)
            case 1: lab.ui.settingsActivity(active: false, background: true)
            case 2: lab.select(lab.main); lab.select(lab.extra)
            case 3: lab.main.renewAccess(epoch: 2)
            case 4: lab.extra.recording = true
            case 5: lab.main.pairing = PairingWait(name: "Pending", expires: .distantFuture)
            case 6: try lab.roster(missing: true)
            case 7: lab.extra.generation += 1
            default:
                let value = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
                lab.main.operations.picker = try lab.main.snapshot(
                    change: .init(operationID: "busy", status: .pending, selection: value))
            }
            lab.extra.onChange?()
            lab.ui.reconcile(in: lab.store)
            XCTAssertTrue(check.cancelled)
            // While another change of this computer waits, the page stays and
            // says that nothing was sent.
            let stays = change == 8
            XCTAssertEqual(lab.ui.editor === model, stays)
            lab.ui.settingsActivity(active: true, background: false)
            check.finish(true)
            XCTAssertEqual(model.state, stays ? .busy : .stale)
            // It says that something changed: nothing was made here.
            XCTAssertFalse(model.delivered)
            XCTAssertEqual(model.outdated, stays)
            XCTAssertNil(model.applyButton)
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    /// The connection breaks, or the list is another one, before the last
    /// button. The page stays and says that nothing was sent. Deleting starts
    /// again with the first button.
    @MainActor
    func testAConfirmationThatNoLongerCountsIsSaidOnThePage() async throws {
        for (confirmed, broken) in [(false, true), (true, true), (true, false)] {
            let lab = try Lab()
            let page = try lab.settings()
            let model = try lab.open(page)
            let check = try lab.start(model)
            if confirmed { check.finish(true) }
            let old = model.applyButton
            XCTAssertEqual(old != nil, confirmed)
            if broken {
                lab.main.operations = .init()
                lab.main.onChange?()
            } else {
                try lab.roster(revision: 9, name: "Garden")
            }
            lab.ui.reconcile(in: lab.store)
            check.finish(true)
            XCTAssertTrue(lab.ui.editor === model, "the page closed without a word")
            XCTAssertTrue(model.outdated)
            XCTAssertNil(model.applyButton)
            XCTAssertEqual(model.state, broken ? .stale : .editing)
            if let old { await model.apply(old) }
            if broken {
                lab.main.renewAccess()
                try lab.roster()
                lab.ui.reconcile(in: lab.store)
            }
            XCTAssertTrue(lab.ui.editor === model)
            XCTAssertTrue(model.outdated)
            XCTAssertTrue(lab.main.submissions.isEmpty)
            model.reviewDeletion(try XCTUnwrap(model.reviewButton))
            XCTAssertEqual(model.state, .review)
            XCTAssertFalse(model.outdated)
            model.cancelReview()
            XCTAssertFalse(model.outdated, "going back is no loss")
        }
    }

    /// The connection breaks right after the last button. The page stays and
    /// says that the computer hasn't confirmed it, until it has.
    @MainActor
    func testAConnectionLostAfterTheLastButtonKeepsThePageUntilTheAnswer() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        let operation = try await lab.submit(model)
        lab.main.operations = .init()
        lab.main.onChange?()
        lab.ui.reconcile(in: lab.store)
        XCTAssertTrue(lab.ui.editor === model, "the page closed without a word")
        XCTAssertEqual(model.state, .unconfirmed)
        XCTAssertNil(model.takeCompletion())
        try lab.settle(operation)
        lab.ui.reconcile(in: lab.store)
        let result = try XCTUnwrap(model.takeCompletion())
        XCTAssertTrue(lab.ui.applied(result, editor: model, from: page, in: lab.store))
        XCTAssertNil(lab.ui.editor)
        XCTAssertEqual(lab.main.submissions, [operation])
    }

    @MainActor
    func testSystemInactivityAllowsReplyButOnlyActiveNamedFinalTapCanSubmit() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        let check = try lab.start(model)
        lab.ui.settingsActivity(active: false, background: false)
        XCTAssertFalse(check.cancelled)
        check.finish(true)
        lab.ui.reconcile(in: lab.store)
        XCTAssertTrue(lab.ui.editor === model)
        XCTAssertEqual(model.state, .confirmed)
        XCTAssertNil(model.applyButton)
        lab.ui.settingsActivity(active: true, background: false)
        let final = try XCTUnwrap(model.applyButton)
        XCTAssertEqual(final.operation.action, .delete(confirmedName: "Café"))
        XCTAssertTrue(lab.main.submissions.isEmpty)
        await model.apply(final)
        XCTAssertEqual(lab.main.submissions, [final.operation])
        XCTAssertNil(model.takeCompletion())
    }

    @MainActor
    func testCompetingRoutesAndNavigationCannotBorrowSettingsGesture() throws {
        let lab = try Lab()
        let page = try lab.settings("provider")
        XCTAssertNil(lab.ui.assistantAction(from: page, in: lab.store))
        lab.ui.settingsNavigation(atRoot: true, from: page)
        let old = try lab.action(page)
        lab.ui.settingsNavigation(atRoot: false, from: page)
        lab.ui.settingsNavigation(atRoot: true, from: page)
        XCTAssertFalse(lab.tap(old, page))
        let model = try lab.open(page)
        let origin = ChatOrigin(lab.store)
        lab.ui.scan(from: page, in: lab.store)
        lab.ui.open(.status, from: origin, in: lab.store)
        XCTAssertTrue(lab.ui.editor === model)
        XCTAssertEqual(lab.ui.page?.id, page.id)
        lab.ui.dismiss(page)
        lab.ui.didDismiss(in: lab.store)
        let context = try XCTUnwrap(AIChoiceEntry(store: lab.store)?.context)
        let panel = AssistantPanel(assistants: lab.store.assistants, selected: lab.store.target,
                                   computers: lab.store.pairedComputers)
        let row = try XCTUnwrap(panel.current)
        let routes: [ChatPresentation.Page.Content] = [.ai(context, nil, row), .scanner(UUID()), .status]
        for route in routes {
            lab.ui.open(route, from: origin, in: lab.store)
            let other = try XCTUnwrap(lab.ui.page)
            XCTAssertNil(lab.ui.assistantAction(from: other, in: lab.store))
            XCTAssertFalse(lab.tap(old, other))
            XCTAssertFalse(lab.tap(old, page))
            XCTAssertEqual(lab.ui.page?.id, other.id)
            lab.ui.dismiss(other)
            lab.ui.didDismiss(in: lab.store)
        }
    }

    @MainActor
    func testScannerConsentRevokesEditorAndBlocksAnotherUntilWithdrawal() throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        let check = try lab.start(model)
        let scanner = PairingScanner(now: { 100 })
        scanner.open(lab.store)
        let other = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let offer = try PairingOffer(assistant: other, relays: ["wss://relay.example"],
                                     secret: Array(repeating: 1, count: 16), name: "Station", expiresAt: 200)
        scanner.read(try offer.payload(), input: scanner.input, camera: false)
        scanner.connect(try XCTUnwrap(scanner.review?.id))
        XCTAssertTrue(lab.store.scannerConsent?.active === scanner)
        lab.ui.reconcile(in: lab.store)
        XCTAssertTrue(check.cancelled)
        XCTAssertNil(lab.ui.page)
        lab.ui.didDismiss(in: lab.store)
        let next = try lab.settings()
        XCTAssertNil(lab.ui.assistantAction(from: next, in: lab.store))
        scanner.close()
        XCTAssertNotNil(lab.ui.assistantAction(from: next, in: lab.store))
        check.finish(true)
        XCTAssertNil(model.applyButton)
    }

    @MainActor
    func testProviderShortcutRequiresReturnToSettingsAndCannotStealNextVisit() throws {
        let lab = try Lab()
        lab.select(lab.main)
        lab.main.operations.picker = nil
        let anchor = try XCTUnwrap(AIChatAnchor(lab.store))
        lab.ui.open(.provider(anchor, nil), from: ChatOrigin(lab.store), in: lab.store)
        let provider = try XCTUnwrap(lab.ui.page)
        XCTAssertNil(lab.ui.assistantAction(from: provider, in: lab.store))
        lab.ui.settingsNavigation(atRoot: true, from: provider)
        let old = try lab.action(provider)
        let model = try lab.open(provider)
        lab.ui.dismiss(provider)
        XCTAssertEqual(model.state, .stale)
        lab.ui.didDismiss(in: lab.store)
        let settings = try lab.settings()
        let fresh = try lab.open(settings)
        lab.ui.settingsNavigation(atRoot: false, from: provider)
        lab.ui.scan(from: provider, in: lab.store)
        XCTAssertFalse(lab.tap(old, settings))
        XCTAssertTrue(lab.ui.editor === fresh)
        XCTAssertEqual(lab.flowCount, 1)
    }

    @MainActor
    func testBackgroundInvalidatesConfirmedButtonAndPreviouslyRenderedAction() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let old = try lab.action(page)
        lab.ui.settingsActivity(active: false, background: true)
        lab.ui.settingsActivity(active: true, background: false)
        XCTAssertFalse(lab.tap(old, page))
        let model = try lab.open(page)
        try lab.start(model).finish(true)
        let final = try XCTUnwrap(model.applyButton)
        lab.ui.settingsActivity(active: false, background: true)
        lab.ui.settingsActivity(active: true, background: false)
        let next = try lab.open(page)
        await model.apply(final)
        await next.apply(final)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertNil(next.applyButton)
        XCTAssertNotNil(next.reviewButton)
    }

    @MainActor
    func testATypedNameOutlivesTheBackgroundAndIsSavedOnTheNewList() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        model.rename("Lib")
        let old = try XCTUnwrap(model.applyButton)
        lab.ui.settingsActivity(active: false, background: true)
        lab.main.operations = .init()
        lab.extra.operations = .init()
        lab.main.onChange?()
        lab.ui.reconcile(in: lab.store)
        lab.ui.settingsActivity(active: true, background: false)
        XCTAssertTrue(lab.ui.editor === model)
        XCTAssertTrue(model.paused)
        XCTAssertNil(model.applyButton)
        model.rename("Library")
        lab.main.renewAccess()
        lab.extra.renewAccess()
        lab.extra.operations.picker = try lab.extra.snapshot(target: lab.member)
        try lab.roster(revision: 9)
        lab.ui.reconcile(in: lab.store)
        XCTAssertTrue(lab.ui.editor === model)
        XCTAssertEqual(model.state, .editing)
        XCTAssertEqual(model.name, "Library")
        await model.apply(old)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        let save = try XCTUnwrap(model.applyButton)
        XCTAssertEqual(save.operation.revision, 9)
        XCTAssertEqual(save.operation.action, .edit(name: "Library", character: nil))
        await model.apply(save)
        XCTAssertEqual(lab.main.submissions, [save.operation])
    }

    /// The field writes its text once more when the tap closes the keyboard.
    @MainActor
    func testTheTapThatClosesTheKeyboardSaves() async throws {
        let lab = try Lab()
        let model = try lab.open(lab.settings())
        model.rename("Library")
        let save = try XCTUnwrap(model.applyButton)
        model.rename("Library")
        await model.apply(save)
        XCTAssertEqual(lab.main.submissions, [save.operation])
    }

    @MainActor
    func testATypedNameEndsWithItsAssistantOrPairing() throws {
        for change in 0...3 {
            let lab = try Lab()
            let page = try lab.settings()
            let model = try lab.open(page)
            model.rename("Library")
            switch change {
            case 0: lab.main.renewAccess(epoch: 2)
            case 1: lab.extra.renewAccess(epoch: 2)
            case 2: try lab.roster(revision: 9, missing: true)
            default: lab.select(lab.main)
            }
            lab.main.onChange?()
            lab.ui.reconcile(in: lab.store)
            XCTAssertNil(lab.ui.editor)
            XCTAssertNil(model.applyButton)
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    @MainActor
    func testLostResultSurvivesSettingsReopenAndRequiresFreshCheckAndNamedRetry() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        let operation = try await lab.submit(model)
        XCTAssertNil(model.takeCompletion())
        lab.ui.dismiss(page)
        lab.ui.didDismiss(in: lab.store)
        lab.main.renewAccess()
        lab.main.operations.retryable = true
        lab.main.onChange?()
        let next = try lab.settings()
        let retry = try lab.open(next)
        XCTAssertEqual(lab.flowCount, 1)
        XCTAssertEqual(retry.state, .unconfirmed)
        XCTAssertNil(retry.applyButton)
        try lab.start(retry).finish(false)
        XCTAssertEqual(retry.state, .denied)
        XCTAssertNil(retry.applyButton)
        retry.authenticate(try XCTUnwrap(retry.verificationButton))
        XCTAssertEqual(lab.checks.count, 3)
        lab.checks.last?.finish(true)
        let final = try XCTUnwrap(retry.applyButton)
        XCTAssertTrue(final.retry)
        XCTAssertEqual(final.operation, operation)
        XCTAssertTrue(lab.main.retries.isEmpty)
        await retry.apply(final)
        XCTAssertEqual(lab.main.retries, [operation.operationID])
        XCTAssertEqual(lab.main.submissions, [operation])
        XCTAssertNil(retry.takeCompletion())
    }

    @MainActor
    func testRefusalBeforeJournalDoesNotBecomeNewEditOnReopen() async throws {
        let lab = try Lab()
        lab.main.accepts = false
        let page = try lab.settings()
        let model = try lab.open(page)
        model.rename("Library")
        let button = try XCTUnwrap(model.applyButton)
        await model.apply(button)
        XCTAssertEqual(model.state, .unconfirmed)
        lab.ui.dismiss(page)
        lab.ui.didDismiss(in: lab.store)
        lab.main.accepts = true
        let reopened = try lab.open(lab.settings())
        XCTAssertEqual(reopened.state, .unconfirmed)
        XCTAssertNil(reopened.applyButton)
        XCTAssertNil(reopened.reviewButton)
        await reopened.apply(button)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertEqual(lab.flowCount, 1)
    }

    @MainActor
    func testMissingMemberAndDisconnectionNeverSettleOrMoveSelection() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        let selection = lab.store.selection
        _ = try await lab.submit(model)
        lab.main.operations.pending = nil
        try lab.roster(revision: 9, missing: true)
        lab.ui.reconcile(in: lab.store)
        XCTAssertNil(model.takeCompletion())
        XCTAssertNil(lab.ui.editor)
        XCTAssertNil(lab.ui.assistantAction(from: page, in: lab.store))
        XCTAssertEqual(lab.store.current?.state, .idle)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
        lab.extra.state = .disconnected
        lab.extra.onChange?()
        lab.ui.reconcile(in: lab.store)
        XCTAssertNil(model.takeCompletion())
        XCTAssertEqual(lab.store.selection, selection)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
        XCTAssertTrue(lab.ui.visible(page, in: lab.store))
        let panel = AssistantPanel(assistants: lab.store.assistants, selected: lab.store.target,
                                   computers: lab.store.pairedComputers)
        XCTAssertEqual(panel.current?.state, .disconnected)
        XCTAssertEqual(panel.sections.last?.id, .disconnected)
    }

    @MainActor
    func testNegativeReplyStaysVisibleAndCannotComplete() async throws {
        let lab = try Lab()
        let page = try lab.settings()
        let model = try lab.open(page)
        let operation = try await lab.submit(model)
        try lab.settle(operation, code: .stopFailed)
        lab.ui.reconcile(in: lab.store)
        XCTAssertTrue(lab.ui.ownsEditor(model, from: page, in: lab.store))
        XCTAssertEqual(model.state, .rejected(.stopFailed))
        XCTAssertNil(model.takeCompletion())
        XCTAssertNil(model.applyButton)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
    }

    @MainActor
    func testExactAppliedDeletionOnceBeforeOrAfterBindingClearsKeepsChatAndRoster() async throws {
        for synchronous in [false, true] {
            let lab = try Lab()
            let page = try lab.settings()
            let model = try lab.open(page)
            let original = ChatOrigin(lab.store)
            let operation = try await lab.submit(model)
            try lab.settle(operation)
            lab.ui.reconcile(in: lab.store)
            let result = try XCTUnwrap(model.takeCompletion())
            XCTAssertNil(model.takeCompletion())
            let roster = lab.store.assistants.map(\.id)
            let reading = lab.main.operations
            model.close()
            // While it goes away it doesn't say that something else changed.
            XCTAssertEqual(model.state, .stale)
            XCTAssertTrue(model.delivered)
            if synchronous { lab.ui.dismissEditor(model, from: page) }
            XCTAssertTrue(lab.ui.applied(result, editor: model, from: page, in: lab.store))
            XCTAssertFalse(lab.ui.applied(result, editor: model, from: page, in: lab.store))
            lab.ui.editorDisappeared(model, from: page)
            XCTAssertNil(lab.ui.editor)
            XCTAssertEqual(lab.ui.page?.id, page.id)
            XCTAssertEqual(lab.main.operations, reading)
            XCTAssertEqual(lab.store.assistants.map(\.id), roster)
            XCTAssertEqual(ChatOrigin(lab.store), original)
            XCTAssertEqual(lab.store.current?.state, .idle)
            XCTAssertNil(lab.ui.awaitingChat)
        }
    }

    @MainActor
    func testAppliedCallbackRechecksExactReceiptOwnerAndPageAfterDismissal() async throws {
        for change in 0...6 {
            let lab = try Lab()
            let page = try lab.settings()
            let model = try lab.open(page)
            let operation = try await lab.submit(model)
            try lab.settle(operation)
            let result = try XCTUnwrap(model.takeCompletion())
            lab.ui.dismissEditor(model, from: page)
            switch change {
            case 0:
                let other = try AssistantOperation(operationID: "different", computer: operation.computer,
                    target: operation.target, revision: operation.revision, action: operation.action)
                try lab.settle(other)
            case 1: try lab.settle(operation, code: .failed)
            case 2: lab.main.renewAccess(epoch: 2)
            case 3: lab.select(lab.main); lab.select(lab.extra)
            case 4: lab.ui.editorDisappeared(model, from: page)
            case 5: lab.ui.settingsActivity(active: false, background: true)
            default:
                lab.ui.dismiss(page)
                lab.ui.didDismiss(in: lab.store)
                _ = try lab.settings()
            }
            XCTAssertFalse(lab.ui.applied(result, editor: model, from: page, in: lab.store))
            XCTAssertEqual(lab.store.currentID, lab.extra.id)
            XCTAssertEqual(lab.main.submissions, [operation])
        }
    }

    @MainActor
    func testStoreReplacementRevokesCheckAndReleasesFlowEvenBetweenSettingsPages() throws {
        for dismissed in [false, true] {
            let ui = ChatPresentation()
            let next = try Lab(ui: ui)
            weak var oldStore: AppStore?
            weak var oldFlow: AssistantSettingsFlow?
            do {
                let lab = try Lab(ui: ui)
                let page = try lab.settings()
                let model = try lab.open(page)
                let check = try lab.start(model)
                oldStore = lab.store
                oldFlow = lab.flow
                if dismissed {
                    ui.dismiss(page)
                    ui.didDismiss(in: lab.store)
                }
                XCTAssertNotNil(oldFlow)
                ui.reconcile(in: next.store)
                XCTAssertTrue(check.cancelled)
                check.finish(true)
                XCTAssertNil(ui.editor)
                XCTAssertNil(ui.page)
                XCTAssertNil(model.applyButton)
            }
            XCTAssertNil(oldFlow)
            XCTAssertNil(oldStore)
            let fresh = try next.open(next.settings())
            XCTAssertEqual(fresh.state, .editing)
            XCTAssertEqual(next.flowCount, 1)
        }
    }
}
