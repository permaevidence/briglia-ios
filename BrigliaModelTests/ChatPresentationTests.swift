import BrigliaLink
import XCTest

final class ChatPresentationTests: XCTestCase {
    /// The removal waits a week for a computer that is off, but an iPhone
    /// that is offline itself can't send it at all.
    func testRemoveSaysWhenTheComputerDoesNotHearOfIt() {
        typealias Contact = ComputerDisconnectModel.Contact
        let up = Relay(id: "a", host: "a", online: true, latencyMs: 0), down = Relay(id: "b", host: "b", online: false, latencyMs: 0)
        XCTAssertEqual(Contact(.idle, relays: [up]), .reached)
        XCTAssertEqual(Contact(.offline(since: .distantPast), relays: [down, up]), .computerAway)
        XCTAssertEqual(Contact(.offline(since: .distantPast), relays: [down]), .phoneOffline)
        XCTAssertEqual(Contact(.offline(since: .distantPast), relays: []), .phoneOffline)
    }

    @MainActor
    private final class Lab {
        let main: AIChoiceLink
        let other: AIChoiceLink
        let store: AppStore
        let ui = ChatPresentation()
        let child: AssistantIdentity

        init() throws {
            let main = try AIChoiceLink()
            let other = try AIChoiceLink(extra: true)
            self.main = main
            self.other = other
            child = try AssistantIdentity(id: "work", generation: "second", key: other.key)
            other.operations.picker = try other.snapshot(target: child)
            let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(other.key)] },
                open: { slot in .init(link: slot == .legacy ? main : other) },
                association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
            let router = AssistantLinkRouter(factory: factory)
            store = AppStore(link: router, isLive: true, scannerConsent: ScannerConsent())
            try roster()
        }

        func roster(_ revision: Int64 = 5, member: AssistantIdentity? = nil, full: Bool = false,
                    reason: ComputerDirectory.Block? = nil) throws {
            var entries = [try ComputerDirectory.Entry(identity: main.identity, character: .bree, name: "Same", state: .free)]
            if let member {
                entries.append(try .init(identity: member, character: .ginger, name: "Ginger", state: .free))
            }
            if full {
                for (i, character) in AssistantCharacter.allCases.dropFirst(entries.count).enumerated() {
                    let identity = try AssistantIdentity(id: "row\(i)", generation: "gen\(i)", key: nil)
                    entries.append(try .init(identity: identity, character: character, name: "Row \(i)", state: .off))
                }
            }
            main.operations.directory = try ComputerDirectory(computer: main.key, revision: revision,
                name: "Desktop", reason: full ? .full : reason, entries: entries)
            main.onChange?()
        }

        func secondComputer() throws {
            let target = try AssistantIdentity(id: "default", generation: "first", key: other.key)
            let basis = try PickerBasis(computer: other.key, target: target, basis: String(repeating: "b", count: 64))
            other.operations.picker = try PickerSnapshot(context: basis, providers: other.providers, active: "chatgpt")
            other.operations.directory = try ComputerDirectory(computer: other.key, revision: 5, name: "Desktop",
                reason: nil, entries: [.init(identity: target, character: .bree, name: "Same", state: .free)])
            other.onChange?()
        }

        var panel: AssistantPanel {
            AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
        }

        func select(_ link: AIChoiceLink) {
            XCTAssertTrue(store.selectChat(store.captureChat(link.id)))
        }

        func action(for link: AIChoiceLink? = nil, using presenter: ChatPresentation? = nil) throws -> DrawerCreation {
            let key = (link ?? main).id
            let section = try XCTUnwrap(panel.sections.first { $0.id == .computer(key) })
            return try XCTUnwrap((presenter ?? ui).drawerAction(section, in: store))
        }

        func present(using presenter: ChatPresentation? = nil) throws -> (ChatPresentation.Page, NewAssistantModel) {
            let presenter = presenter ?? ui
            let captured = try action(using: presenter)
            XCTAssertTrue(presenter.create(captured, panel: panel, in: store))
            let item = try XCTUnwrap(presenter.page)
            guard case .creation(_, let model) = item.content else { throw Failure.wrongPage }
            return (item, model)
        }

        func submit() async throws -> (ChatPresentation.Page, NewAssistantModel, AssistantOperation) {
            let (page, model) = try present()
            let displayed = try XCTUnwrap(model.button)
            await model.apply(displayed)
            XCTAssertEqual(main.submissions, [displayed.operation])
            XCTAssertNil(model.takeCompletion())
            return (page, model, displayed.operation)
        }

        func settle(_ operation: AssistantOperation) throws {
            main.renewAccess()
            main.operations.pending = nil
            main.operations.receipt = try AssistantOperationResult(for: operation, code: .applied, resolved: child, revision: 6)
            main.operations.directory = nil
            main.operations.picker = nil
            main.onChange?()
        }

        func complete() async throws {
            other.state = .connecting
            other.onChange?()
            let (page, model, operation) = try await submit()
            try settle(operation)
            let result = try XCTUnwrap(model.takeCompletion())
            ui.dismiss(page)
            ui.created(result, from: page, in: store)
            XCTAssertNil(ui.awaitingChat)
            ui.didDismiss(in: store)
            XCTAssertEqual(ui.awaitingChat, operation.operationID)
            try roster(6, member: child)
            await ui.advance(in: store)
            XCTAssertEqual(store.currentID, main.id)
        }

        func ready() async {
            other.state = .idle
            other.onChange?()
            await ui.advance(in: store)
        }

        enum Failure: Error { case wrongPage }
    }

    @MainActor
    func testSameNameComputersUseOnlyCapturedRouterAndMainOnce() async throws {
        let lab = try Lab()
        try lab.secondComputer()
        XCTAssertEqual(lab.panel.sections.count, 2)
        let action = try lab.action(for: lab.other)
        XCTAssertNotEqual(action, try lab.action())
        XCTAssertTrue(lab.ui.create(action, panel: lab.panel, in: lab.store))
        XCTAssertFalse(lab.ui.create(action, panel: lab.panel, in: lab.store))
        guard case .creation(_, let model)? = lab.ui.page?.content else { return XCTFail() }
        XCTAssertTrue(model.flow.link === lab.store.scannerRouter)
        let ticket = try XCTUnwrap(model.button)
        await model.apply(ticket)
        XCTAssertEqual(lab.other.submissions.map(\.computer), [lab.other.key])
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertEqual(lab.store.currentID, lab.main.id)
    }

    @MainActor
    func testStaleDrawerButtonsCannotAcquireNewAuthority() throws {
        for change in 0...6 {
            let lab = try Lab()
            lab.select(lab.other)
            let action = try lab.action()
            switch change {
            case 0: try lab.roster(6)
            case 1: lab.main.renewAccess()
            case 2: lab.main.renewAccess(epoch: 2)
            case 3: lab.other.renewAccess(epoch: 2)
            case 4: lab.select(lab.main); lab.select(lab.other)
            case 5: lab.other.recording = true
            default: lab.main.generation += 1
            }
            lab.main.onChange?()
            XCTAssertFalse(lab.ui.create(action, panel: lab.panel, in: lab.store))
            XCTAssertNil(lab.ui.page)
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    @MainActor
    func testAFormStaysOpenWhileTheComputerIsOutOfReach() async throws {
        let lab = try Lab()
        lab.select(lab.other)
        let (page, model) = try lab.present()
        model.rename("Studio")
        let picker = try XCTUnwrap(lab.main.operations.picker)
        lab.main.operations = .init()
        lab.other.operations = .init()
        lab.main.onChange?()
        lab.ui.reconcile(in: lab.store)
        XCTAssertEqual(lab.ui.page?.id, page.id)
        XCTAssertNil(model.button)
        lab.main.renewAccess()
        lab.other.renewAccess()
        lab.main.operations.picker = picker
        try lab.roster(6)
        lab.ui.reconcile(in: lab.store)
        XCTAssertEqual(lab.ui.page?.id, page.id)
        XCTAssertEqual(model.name, "Studio")
        XCTAssertEqual(model.button?.operation.revision, 6)
        lab.other.renewAccess(epoch: 2)
        lab.ui.reconcile(in: lab.store)
        XCTAssertNil(lab.ui.page)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testTheAISheetStaysOpenWhileTheAssistantIsOutOfReach() throws {
        let lab = try Lab()
        let context = try XCTUnwrap(AIChoiceEntry(store: lab.store)?.context)
        lab.ui.open(.ai(context, nil, try XCTUnwrap(lab.panel.current)), from: ChatOrigin(lab.store), in: lab.store)
        let page = try XCTUnwrap(lab.ui.page)
        lab.main.operations = .init()
        lab.main.onChange?()
        lab.ui.reconcile(in: lab.store)
        XCTAssertEqual(lab.ui.page?.id, page.id)
        XCTAssertTrue(context.waiting(in: lab.store))
        lab.main.renewAccess(epoch: 2)
        lab.ui.reconcile(in: lab.store)
        XCTAssertNil(lab.ui.page)
    }

    @MainActor
    func testOwnershipLossClosesPresentedFormAndRevokesDisplayedApply() async throws {
        let lab = try Lab()
        lab.select(lab.other)
        let (_, model) = try lab.present()
        let apply = try XCTUnwrap(model.button)
        lab.main.renewAccess(epoch: 2)
        lab.ui.reconcile(in: lab.store)
        XCTAssertNil(lab.ui.page)
        await model.apply(apply)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testDismissReconnectAndRestartCanOnlyRetryOriginalAfterLastSlot() async throws {
        for restart in [false, true] {
            let lab = try Lab()
            let (page, model, operation) = try await lab.submit()
            lab.ui.dismiss(page)
            lab.ui.didDismiss(in: lab.store)
            lab.main.operations.access = nil
            lab.main.onChange?()
            lab.main.renewAccess()
            lab.main.operations.retryable = true
            try lab.roster(6, member: lab.child, full: true)
            XCTAssertNil(lab.panel.sections.first?.creation)
            let presenter = restart ? ChatPresentation() : lab.ui
            let action = try lab.action(using: presenter)
            XCTAssertTrue(action.recovering)
            XCTAssertEqual(action.pending, operation)
            let (_, resumed) = try lab.present(using: presenter)
            XCTAssertEqual(model.flow === resumed.flow, !restart)
            let retry = try XCTUnwrap(resumed.button)
            XCTAssertTrue(retry.retry)
            XCTAssertEqual(retry.operation, operation)
            await resumed.apply(retry)
            XCTAssertEqual(lab.main.retries, [operation.operationID])
            XCTAssertEqual(lab.main.submissions.count, 1)
        }
    }

    @MainActor
    func testRecoveryDoesNotBecomeNewOrMoveToAnotherOwnerOrOperation() async throws {
        for change in 0...4 {
            let lab = try Lab()
            let (page, _, operation) = try await lab.submit()
            lab.ui.dismiss(page)
            lab.ui.didDismiss(in: lab.store)
            let action = try lab.action()
            XCTAssertTrue(action.recovering)
            switch change {
            case 0:
                lab.main.renewAccess(epoch: 2)
                XCTAssertNil(lab.ui.drawerAction(try XCTUnwrap(lab.panel.sections.first), in: lab.store))
            case 1: lab.main.operations.pending = nil
            case 2:
                lab.main.operations.pending = try AssistantOperation(operationID: "different", computer: lab.main.key,
                    target: lab.main.identity, revision: 5, action: operation.action)
            case 3:
                lab.main.operations.pending = try AssistantOperation(operationID: operation.operationID, computer: lab.main.key,
                    target: lab.main.identity, revision: 5, action: .create(name: "Other", character: .tofu, choice: nil))
            default:
                lab.main.operations.pending = try AssistantOperation(operationID: "edit", computer: lab.main.key,
                    target: lab.main.identity, revision: 5, action: .edit(name: "Other", character: nil))
                XCTAssertNil(lab.ui.drawerAction(try XCTUnwrap(lab.panel.sections.first), in: lab.store))
            }
            XCTAssertFalse(lab.ui.create(action, panel: lab.panel, in: lab.store))
            XCTAssertNil(lab.ui.page)
            XCTAssertTrue(lab.main.retries.isEmpty)
            XCTAssertEqual(lab.main.submissions, [operation])
        }
    }

    @MainActor
    func testMatchingNameAndAdmissionDoNotNavigateWithoutAppliedReceipt() async throws {
        let lab = try Lab()
        let (_, model, operation) = try await lab.submit()
        try lab.roster(6, member: lab.child)
        await lab.ui.advance(in: lab.store)
        XCTAssertNil(model.takeCompletion())
        lab.main.operations.pending = nil
        lab.main.operations.receipt = try AssistantOperationResult(for: operation, code: .failed)
        XCTAssertNil(model.takeCompletion())
        await lab.ui.advance(in: lab.store)
        XCTAssertEqual(lab.store.currentID, lab.main.id)
        XCTAssertNil(lab.ui.awaitingChat)
    }

    @MainActor
    func testAppliedResultOpensOnceAfterPassiveConnection() async throws {
        let lab = try Lab()
        let selection = lab.store.selection
        try await lab.complete()
        XCTAssertEqual(lab.store.selection, selection)
        await lab.ready()
        XCTAssertEqual(lab.store.currentID, lab.other.id)
        XCTAssertNil(lab.ui.awaitingChat)
        lab.select(lab.main)
        await lab.ready()
        XCTAssertEqual(lab.store.currentID, lab.main.id)
    }

    @MainActor
    func testLaterSelectionPresentationGestureRecordingOrEpochEndsHandoff() async throws {
        for change in 0...5 {
            let lab = try Lab()
            try await lab.complete()
            switch change {
            case 0: lab.select(lab.other); lab.select(lab.main)
            case 1: lab.select(lab.main)
            case 2:
                lab.ui.open(.settings(nil), from: ChatOrigin(lab.store), in: lab.store)
                lab.ui.dismiss(try XCTUnwrap(lab.ui.page))
                lab.ui.didDismiss(in: lab.store)
            case 3: lab.ui.interrupt()
            case 4:
                lab.main.recording = true
                lab.ui.reconcile(in: lab.store)
                lab.main.recording = false
            default: lab.main.renewAccess(epoch: 2)
            }
            let selection = lab.store.selection
            await lab.ready()
            XCTAssertEqual(lab.store.currentID, lab.main.id)
            XCTAssertEqual(lab.store.selection, selection)
            XCTAssertNil(lab.ui.awaitingChat)
        }
    }

    @MainActor
    func testAccountsSwitchesOnlyAtGestureAndDismissalCannotRetarget() throws {
        for change in 0...5 {
            let lab = try Lab()
            try lab.secondComputer()
            lab.select(lab.other)
            let (page, model) = try lab.present()
            model.chooseAI()
            let picker = try XCTUnwrap(model.picker)
            let context = try XCTUnwrap(model.accounts(from: picker))
            if change == 1 { lab.other.renewAccess(epoch: 2) }
            if change == 2 { lab.main.renewAccess() }
            lab.ui.dismiss(page)
            lab.ui.accounts(context, from: page, in: lab.store)
            let rejected = change == 1 || change == 2
            XCTAssertEqual(lab.store.currentID, rejected ? lab.other.id : lab.main.id)
            XCTAssertNil(lab.ui.page)
            if change == 3 { lab.select(lab.other); lab.select(lab.main) }
            if change == 4 { lab.main.renewAccess() }
            if change == 5 { lab.ui.interrupt() }
            let selection = lab.store.selection
            lab.ui.didDismiss(in: lab.store)
            XCTAssertEqual(lab.store.selection, selection)
            if change == 0 {
                guard case .provider(let anchor, _)? = lab.ui.page?.content else { return XCTFail() }
                XCTAssertEqual(anchor.chat, context.source)
                XCTAssertTrue(anchor.visible(in: lab.store))
            } else {
                XCTAssertNil(lab.ui.page)
            }
        }
    }

    @MainActor
    func testOldPickerAndProviderCallbacksAreInertOnIdenticalReopen() throws {
        let lab = try Lab()
        let origin = ChatOrigin(lab.store)
        let context = try XCTUnwrap(AIChoiceEntry(store: lab.store)?.context)
        let content = ChatPresentation.Page.Content.ai(context, nil, try XCTUnwrap(lab.panel.current))
        lab.ui.open(content, from: origin, in: lab.store)
        let first = try XCTUnwrap(lab.ui.page)
        lab.ui.dismiss(first)
        lab.ui.didDismiss(in: lab.store)
        lab.ui.open(content, from: origin, in: lab.store)
        let second = try XCTUnwrap(lab.ui.page)
        lab.ui.accounts(context, from: first, in: lab.store)
        lab.ui.scan(from: second, in: lab.store)
        XCTAssertEqual(lab.ui.page?.id, second.id)
        lab.ui.accounts(context, from: second, in: lab.store)
        lab.ui.didDismiss(in: lab.store)
        let provider = try XCTUnwrap(lab.ui.page)
        lab.ui.dismiss(provider)
        lab.ui.didDismiss(in: lab.store)
        lab.ui.open(.settings(nil), from: origin, in: lab.store)
        let settings = try XCTUnwrap(lab.ui.page)
        lab.ui.scan(from: provider, in: lab.store)
        XCTAssertEqual(lab.ui.page?.id, settings.id)
        lab.select(lab.other)
        lab.select(lab.main)
        lab.ui.scan(from: settings, in: lab.store)
        lab.ui.reconcile(in: lab.store)
        lab.ui.didDismiss(in: lab.store)
        XCTAssertNil(lab.ui.page)
    }

    @MainActor
    func testLegacyProviderAndScannerKeepExactSessionAndOrigin() throws {
        let lab = try Lab()
        lab.main.operations.picker = nil
        let entry = try XCTUnwrap(AIChoiceEntry(store: lab.store))
        XCTAssertNil(entry.context)
        lab.ui.open(.provider(entry.anchor, nil), from: ChatOrigin(lab.store), in: lab.store)
        lab.ui.scan(from: try XCTUnwrap(lab.ui.page), in: lab.store)
        lab.ui.didDismiss(in: lab.store)
        let scanner = try XCTUnwrap(lab.ui.page)
        guard case .scanner(let session) = scanner.content else { return XCTFail() }
        XCTAssertTrue(lab.ui.scanning(session, in: lab.store))
        lab.ui.dismiss(scanner)
        lab.ui.didDismiss(in: lab.store)
        let another = UUID()
        lab.ui.open(.scanner(another), from: ChatOrigin(lab.store), in: lab.store)
        lab.ui.dismiss(scanner)
        XCTAssertFalse(lab.ui.scanning(session, in: lab.store))
        XCTAssertTrue(lab.ui.scanning(another, in: lab.store))
        _ = lab.store.beginSelection()
        XCTAssertTrue(lab.ui.scanning(another, in: lab.store))
        lab.select(lab.other)
        lab.select(lab.main)
        XCTAssertFalse(lab.ui.scanning(another, in: lab.store))
        lab.ui.reconcile(in: lab.store)
        XCTAssertNil(lab.ui.page)
    }

    /// The AI choices are late and the list is still on its way.
    @MainActor
    func testTheProviderPageOpensWhileTheComputerIsStillAsked() throws {
        let lab = try Lab()
        lab.main.operations.picker = nil
        lab.main.operations.choices = .late
        lab.main.operations.refreshing = true
        let entry = try XCTUnwrap(AIChoiceEntry(store: lab.store))
        lab.ui.open(.provider(entry.anchor, nil), from: ChatOrigin(lab.store), in: lab.store)
        XCTAssertNotNil(lab.ui.page)
    }

    @MainActor
    func testSettingsScannerHandoffRechecksAfterAnimation() throws {
        let lab = try Lab()
        lab.ui.open(.settings(nil), from: ChatOrigin(lab.store), in: lab.store)
        let settings = try XCTUnwrap(lab.ui.page)
        lab.ui.scan(from: settings, in: lab.store)
        XCTAssertNil(lab.ui.page)
        lab.select(lab.other)
        lab.select(lab.main)
        lab.ui.didDismiss(in: lab.store)
        XCTAssertNil(lab.ui.page)
    }

    @MainActor
    func testSampleSettingsAndScannerNeedNoOperationsOrLiveRouter() throws {
        let sample = try AIChoiceLink()
        let store = AppStore(link: sample)
        let ui = ChatPresentation()
        XCTAssertNil(AIChoiceEntry(store: store))
        ui.open(.settings("provider"), from: ChatOrigin(store), in: store)
        ui.scan(from: try XCTUnwrap(ui.page), in: store)
        ui.didDismiss(in: store)
        guard case .scanner(let session)? = ui.page?.content else { return XCTFail() }
        XCTAssertTrue(ui.scanning(session, in: store))
        XCTAssertTrue(sample.submissions.isEmpty)
    }

    @MainActor
    func testRecoveryReceiptNeverRestoresDismissedNavigation() async throws {
        let lab = try Lab()
        let (initial, _, operation) = try await lab.submit()
        lab.ui.dismiss(initial)
        lab.ui.didDismiss(in: lab.store)
        try lab.roster(6, member: lab.child, full: true)
        let (page, resumed) = try lab.present()
        try lab.settle(operation)
        let result = try XCTUnwrap(resumed.takeCompletion())
        lab.ui.created(result, from: page, in: lab.store)
        lab.ui.didDismiss(in: lab.store)
        try lab.roster(6, member: lab.child, full: true)
        await lab.ready()
        XCTAssertNil(lab.ui.awaitingChat)
        XCTAssertEqual(lab.store.currentID, lab.main.id)
    }

    @MainActor
    func testGestureDuringDismissalCancelsAndOldFormCannotReplaceNewSheet() async throws {
        let lab = try Lab()
        let (page, model, operation) = try await lab.submit()
        try lab.settle(operation)
        let result = try XCTUnwrap(model.takeCompletion())
        lab.ui.created(result, from: page, in: lab.store)
        lab.ui.interrupt()
        lab.ui.open(.status, from: ChatOrigin(lab.store), in: lab.store)
        let status = try XCTUnwrap(lab.ui.page)
        lab.ui.created(result, from: page, in: lab.store)
        lab.ui.didDismiss(in: lab.store)
        try lab.roster(6, member: lab.child)
        await lab.ready()
        XCTAssertEqual(lab.ui.page?.id, status.id)
        XCTAssertNil(lab.ui.awaitingChat)
        XCTAssertEqual(lab.store.currentID, lab.main.id)
    }

    /// "New assistant" stays in the list and says why it can't be used.
    @MainActor
    func testNewAssistantSaysWhyItCannotBeUsed() throws {
        func why(_ change: @MainActor (Lab) throws -> Void) throws -> AssistantObstacle? {
            let lab = try Lab()
            _ = try lab.action()
            try change(lab)
            lab.main.onChange?()
            lab.other.onChange?()
            let section = try XCTUnwrap(lab.panel.sections.first { $0.rows.first?.target?.assistant == lab.main.id })
            XCTAssertNil(lab.ui.drawerAction(section, in: lab.store))
            return AssistantObstacle(creatingOn: section, in: lab.store)
        }
        XCTAssertEqual(try why { try $0.roster(full: true) }, .full)
        XCTAssertEqual(try why { try $0.roster(reason: .updateHost) }, .updateApp)
        XCTAssertEqual(try why { try $0.roster(reason: .busy) }, .busy)
        XCTAssertEqual(try why { try $0.roster(reason: .unavailable) }, .unavailable)
        XCTAssertEqual(try why { $0.main.state = .offline(since: .distantPast) }, .unreachable("Same"))
        // "Not any more" can also have meant one request only. It says that
        // the connection ended once the computer can't be reached either.
        for (state, expected) in [(AssistantState.offline(since: .distantPast), AssistantObstacle.ended(name: "Same", alone: true)),
                                  (.connecting, .waiting)] {
            XCTAssertEqual(try why {
                let request = try AssistantOperation(operationID: "edit", computer: $0.main.key, target: $0.main.identity,
                                                     revision: 5, action: .edit(name: "Other", character: nil))
                $0.main.operations.receipt = try AssistantOperationResult(for: request, code: .revoked)
                $0.main.state = state
            }, expected)
        }
        XCTAssertEqual(try why { $0.main.state = .connecting }, .waiting)
        XCTAssertEqual(try why { $0.main.operations.directory = nil }, .waiting)
        XCTAssertEqual(try why { $0.main.operations.directory = nil; $0.main.operations.refreshing = true }, .loading)
        // The last list is known while the next one is on its way.
        XCTAssertEqual(try why {
            try $0.roster(reason: .updateHost)
            $0.main.operations.known = $0.main.operations.directory
            $0.main.operations.directory = nil
        }, .updateApp)
        // Released versions without a list, and the first one after them.
        for (version, expected) in [("0.2.85", AssistantObstacle.update), ("0.2.86", .update), ("0.2.87", .waiting)] {
            XCTAssertEqual(try why { $0.main.operations.directory = nil; $0.main.version = version }, expected)
        }
        // Also when the computer went back to one of them after sending a list.
        // Without its version it hasn't answered since the app was opened.
        for (version, expected) in [("0.2.86", AssistantObstacle.update), ("0.2.87", .waiting), ("", .waiting)] {
            XCTAssertEqual(try why {
                $0.main.operations.known = $0.main.operations.directory
                $0.main.operations.directory = nil
                $0.main.version = version
            }, expected, version)
        }
        XCTAssertEqual(try why { $0.main.operations.directory = nil; $0.main.operations.computer = $0.other.key }, .first)
        XCTAssertEqual(try why {
            $0.main.operations.pending = try AssistantOperation(operationID: "edit", computer: $0.main.key,
                target: $0.main.identity, revision: 5, action: .edit(name: "Other", character: nil))
        }, .unconfirmed)
    }

    /// The computer sends the same reason when the app there is up to date but
    /// was started before the update: the sentence helps then too.
    @MainActor
    func testTheReasonToUpdateTheMacAppAlsoSaysToRestart() throws {
        let sentence = AssistantObstacle.updateApp.text
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for (language, restart) in [("en", "restart the computer"), ("it", "riavvia il computer")] {
            let data = try Data(contentsOf: root.appendingPathComponent("Briglia/\(language).lproj/Localizable.strings"))
            let table = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
            XCTAssertTrue(try XCTUnwrap(table[sentence], language).contains(restart), language)
        }
    }

    /// The computer's first assistant creates it, whichever chat is open:
    /// also one that is off, out of reach or no longer connected.
    @MainActor
    func testNewAssistantWorksWhateverTheConnectionOfTheOpenChat() async throws {
        for state in [AssistantState.idle, .offline(since: .distantPast), .disconnected] {
            let lab = try Lab()
            lab.select(lab.other)
            lab.other.operations = .init()
            lab.other.state = state
            lab.other.onChange?()
            let (page, model) = try lab.present()
            lab.ui.reconcile(in: lab.store)
            XCTAssertEqual(lab.ui.page?.id, page.id)
            let button = try XCTUnwrap(model.button)
            await model.apply(button)
            XCTAssertEqual(lab.main.submissions, [button.operation])
            XCTAssertTrue(lab.other.submissions.isEmpty)
            XCTAssertEqual(lab.store.currentID, lab.other.id)
        }
    }

    @MainActor
    func testDismissedRequestDoesNotKeepPresenterOrFlowAlive() async throws {
        weak var presenter: ChatPresentation?
        weak var flow: NewAssistantFlow?
        do {
            let lab = try Lab()
            let (page, model, _) = try await lab.submit()
            presenter = lab.ui
            flow = model.flow
            lab.ui.dismiss(page)
            lab.ui.didDismiss(in: lab.store)
            XCTAssertNotNil(flow)
        }
        XCTAssertNil(presenter)
        XCTAssertNil(flow)
    }
}
