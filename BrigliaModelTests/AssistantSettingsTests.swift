import BrigliaLink
import XCTest

final class AssistantSettingsTests: XCTestCase {
    /// Also permits out-of-order replies after cancellation.
    @MainActor
    private final class Check: AssistantOwnerCheck {
        private var reply: (@MainActor @Sendable (Bool) -> Void)?
        private(set) var cancelled = false
        private(set) var name = ""
        let hasPasscode: Bool

        init(hasPasscode: Bool) { self.hasPasscode = hasPasscode }

        func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
            XCTAssertNil(reply)
            self.name = name
            reply = completion
        }

        func cancel() { cancelled = true }
        func finish(_ success: Bool) { reply?(success) }
    }

    @MainActor
    private final class Lab {
        let main: AIChoiceLink
        let extra: AIChoiceLink
        let identity: AssistantIdentity
        let store: AppStore
        var checks: [Check] = []
        var hasPasscode = true
        lazy var flow = makeFlow()

        /// `broken`: the place of another computer's chat, which can't be opened.
        init(broken: LinkSlot? = nil) throws {
            let main = try AIChoiceLink()
            let extra = try AIChoiceLink(extra: true)
            self.main = main
            self.extra = extra
            identity = try AssistantIdentity(id: "notes", generation: "second", key: extra.key)
            extra.operations.picker = try extra.snapshot(target: identity)
            let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(extra.key)] + [broken].compactMap { $0 } },
                open: { slot in
                    guard slot != broken else { throw LinkSlotFactory.Failure.unavailable }
                    return .init(link: slot == .legacy ? main : extra)
                },
                association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
            store = AppStore(link: AssistantLinkRouter(factory: factory), isLive: true)
            try roster()
            select(extra)
        }

        func makeFlow() -> AssistantSettingsFlow {
            AssistantSettingsFlow(store: store) { [weak self] in
                let check = Check(hasPasscode: self?.hasPasscode ?? true)
                self?.checks.append(check)
                return check
            }
        }

        func roster(revision: Int64 = 8, name: String = "Café", character: AssistantCharacter = .tofu,
                    computer: String = "Station", replacement: AssistantIdentity? = nil,
                    missing: Bool = false, state: ComputerDirectory.State = .working,
                    primaryState: ComputerDirectory.State = .free, full: Bool = false) throws {
            var rows = [try ComputerDirectory.Entry(identity: main.identity, character: .ginger,
                                                      name: "Primary", state: primaryState)]
            if !missing {
                rows.append(try .init(identity: replacement ?? identity, character: character, name: name, state: state))
            }
            if full {
                for slot in AssistantCharacter.allCases where !rows.contains(where: { $0.character == slot }) {
                    let target = try AssistantIdentity(id: slot.rawValue, generation: slot.rawValue, key: nil)
                    rows.append(try .init(identity: target, character: slot, name: slot.rawValue, state: .off))
                }
            }
            main.operations.directory = try ComputerDirectory(computer: main.key, revision: revision,
                name: computer, reason: full ? .full : nil, entries: rows)
            main.onChange?()
        }

        func select(_ link: AIChoiceLink) {
            XCTAssertTrue(store.selectChat(store.captureChat(link.id)))
        }

        var scope: AssistantSettingsScope? { AssistantSettingsScope(from: ChatOrigin(store), in: store) }

        func open() throws -> AssistantSettingsModel {
            let captured = try XCTUnwrap(scope)
            return try XCTUnwrap(flow.prepare(captured))
        }

        func start(_ page: AssistantSettingsModel) throws -> Check {
            page.reviewDeletion(try XCTUnwrap(page.reviewButton))
            XCTAssertNil(page.applyButton)
            let button = try XCTUnwrap(page.verificationButton)
            page.authenticate(button)
            XCTAssertEqual(page.state, .authenticating)
            XCTAssertNil(page.applyButton)
            let check = try XCTUnwrap(checks.last)
            XCTAssertEqual(check.name, page.scope.entry.name)
            return check
        }

        func verify(_ page: AssistantSettingsModel) throws -> AssistantSettingsModel.Button {
            try start(page).finish(true)
            return try XCTUnwrap(page.applyButton)
        }

        func submit() async throws -> (AssistantSettingsModel, AssistantOperation) {
            let page = try open()
            let button = try verify(page)
            await page.apply(button)
            return (page, try XCTUnwrap(main.submissions.first))
        }

        func submitRename(_ name: String) async throws -> (AssistantSettingsModel, AssistantOperation) {
            let page = try open()
            page.rename(name)
            await page.apply(try XCTUnwrap(page.applyButton))
            return (page, try XCTUnwrap(main.submissions.first))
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

        func restart(_ operation: AssistantOperation) throws {
            let owner = try XCTUnwrap(main.operations.access?.owner)
            var journal = AssistantJournal(owner: owner)
            journal.pending = operation
            journal.attempts = ["ao.00000000-0000-0000-0000-000000000001"]
            var desk = AssistantDesk()
            desk.restore(try AssistantJournal(owner: owner, encoded: journal.encoded()))
            main.renewAccess()
            main.operations.pending = desk.report.pending
            main.operations.retryable = true
            flow = makeFlow()
            main.onChange?()
        }
    }

    @MainActor
    func testMainRejectsForeignReviewVerificationAndFinalButtonsButCanEdit() async throws {
        let lab = try Lab()
        let extra = try lab.open()
        let review = try XCTUnwrap(extra.reviewButton)
        extra.reviewDeletion(review)
        let verify = try XCTUnwrap(extra.verificationButton)
        extra.authenticate(verify)
        lab.checks.first?.finish(true)
        let final = try XCTUnwrap(extra.applyButton)
        lab.select(lab.main)
        let page = try lab.open()
        XCTAssertTrue(page.isMain)
        page.reviewDeletion(review)
        page.authenticate(verify)
        await page.apply(final)
        XCTAssertNil(page.reviewButton)
        XCTAssertNil(page.applyButton)
        XCTAssertEqual(lab.checks.count, 1)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        page.rename("Calendar")
        let edit = try XCTUnwrap(page.applyButton)
        await page.apply(edit)
        XCTAssertEqual(lab.main.submissions.map(\.target), [lab.main.identity])
        XCTAssertEqual(edit.operation.action, .edit(name: "Calendar", character: nil))
    }

    @MainActor
    func testOnlyFreePortraitsAndCharacterOnlyEditRetainsName() async throws {
        let lab = try Lab()
        let page = try lab.open()
        XCTAssertEqual(page.free, [.bree, .domino, .rigatoni, .hugo, .mango, .verdi])
        XCTAssertNil(page.applyButton)
        page.select(.ginger)
        XCTAssertEqual(page.character, .tofu)
        page.select(.verdi)
        XCTAssertEqual(page.name, "Café")
        XCTAssertNil(page.reviewButton)
        let button = try XCTUnwrap(page.applyButton)
        XCTAssertEqual(button.operation.action, .edit(name: nil, character: .verdi))
        await page.apply(button)
        await page.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
        XCTAssertEqual(button.operation.target, lab.identity)
        XCTAssertEqual(button.operation.revision, 8)
        XCTAssertTrue(lab.extra.submissions.isEmpty)
        XCTAssertTrue(lab.checks.isEmpty)
        XCTAssertNil(page.takeCompletion())
        try lab.settle(button.operation)
        try lab.roster(revision: 9, character: .verdi)
        XCTAssertEqual(page.takeCompletion()?.operation, button.operation)
        XCTAssertNil(page.takeCompletion())
    }

    @MainActor
    func testCombinedEditRejectsInvalidAndStaleDraftEvenAfterRoundTrip() async throws {
        let lab = try Lab()
        let page = try lab.open()
        for invalid in ["", " ", "primary", "Primary ", " CONFIRM", "Confirm", "a\nb", String(repeating: "a", count: 41)] {
            page.rename(invalid)
            XCTAssertFalse(page.nameAvailable)
            XCTAssertNotNil(page.nameProblem)
            XCTAssertNil(page.applyButton)
        }
        page.rename("Studio")
        page.select(.hugo)
        XCTAssertEqual(page.name, "Studio")
        let old = try XCTUnwrap(page.applyButton)
        page.select(.tofu)
        page.select(.hugo)
        await page.apply(old)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        let current = try XCTUnwrap(page.applyButton)
        await page.apply(current)
        XCTAssertEqual(lab.main.submissions.map(\.action), [.edit(name: "Studio", character: .hugo)])
    }

    /// Keyboards add a space after a suggested word.
    @MainActor
    func testSpacesAroundTheNameAreNotSentAndAreNoChange() async throws {
        let lab = try Lab()
        let page = try lab.open()
        page.rename("Café ")
        XCTAssertFalse(page.changed)
        XCTAssertNil(page.nameProblem)
        XCTAssertNil(page.applyButton)
        XCTAssertNotNil(page.reviewButton, "nothing was changed, so nothing has to be saved first")
        try lab.roster(revision: 9)
        page.reconcile()
        XCTAssertEqual(page.name, "Café ", "a new list took the space before the next word")
        page.rename(" Studio ")
        XCTAssertEqual(page.name, " Studio ")
        XCTAssertEqual(page.finalName, "Studio")
        let button = try XCTUnwrap(page.applyButton)
        XCTAssertEqual(button.operation.action, .edit(name: "Studio", character: nil))
        await page.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
        XCTAssertEqual(page.finalName, "Studio")
    }

    @MainActor
    func testFullRosterAllowsRenameAndOwnCharacterOnly() throws {
        let lab = try Lab()
        try lab.roster(full: true)
        let page = try lab.open()
        XCTAssertEqual(page.choices, [.tofu])
        XCTAssertTrue(page.free.isEmpty)
        XCTAssertNotNil(page.reviewButton)
        page.rename("Research")
        XCTAssertEqual(page.applyButton?.operation.action, .edit(name: "Research", character: nil))
    }

    @MainActor
    func testIdenticalComputerAndAssistantNamesStillUseSelectedKeyAndLabel() async throws {
        let lab = try Lab()
        try lab.roster(missing: true)
        let target = try AssistantIdentity(id: "default", generation: "first", key: lab.extra.key)
        lab.extra.operations.picker = nil
        lab.extra.operations.directory = try ComputerDirectory(computer: lab.extra.key, revision: 8,
            name: "Station", reason: nil,
            entries: [.init(identity: target, character: .ginger, name: "Primary", state: .free)])
        lab.extra.onChange?()
        let page = try lab.open()
        XCTAssertEqual(page.scope.computerLabel, "Station · 2")
        page.rename("Library")
        let button = try XCTUnwrap(page.applyButton)
        await page.apply(button)
        XCTAssertEqual(lab.extra.submissions.map(\.computer), [lab.extra.key])
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertEqual(lab.store.currentID, lab.extra.id)
    }

    @MainActor
    func testLegacyUnverifiedOffMissingAndConflictingLinksOfferNoScope() throws {
        for change in 0...4 {
            let lab = try Lab()
            let old = try XCTUnwrap(lab.scope)
            switch change {
            case 0: lab.main.operations = .init()
            case 1: lab.main.operations.access = lab.extra.operations.access
            case 2: try lab.roster(primaryState: .off)
            case 3: try lab.roster(missing: true)
            default: lab.main.operations.picker = lab.extra.operations.picker
            }
            lab.extra.onChange?()
            XCTAssertNil(lab.scope)
            XCTAssertNil(lab.flow.prepare(old))
            XCTAssertTrue(lab.main.submissions.isEmpty)
        }
    }

    /// Every change goes over the first assistant's connection. The chat
    /// that is open can be out of reach or no longer connected.
    @MainActor
    func testTheConnectionOfTheOpenChatMakesNoDifference() async throws {
        for change in 0...3 {
            let lab = try Lab()
            let page = try lab.open()
            page.rename("Studio")
            let button = try XCTUnwrap(page.applyButton)
            switch change {
            case 0: lab.extra.operations = .init()
            case 1: lab.extra.operations.picker = nil
            case 2: lab.extra.operations.picker = try lab.extra.snapshot()
            default: lab.extra.state = .offline(since: .distantPast)
            }
            lab.extra.onChange?()
            page.reconcile()
            // From where the page was opened, as the app itself asks.
            XCTAssertEqual(AssistantSettingsScope(page.scope.member, from: page.scope.origin, in: lab.store), page.scope,
                           "change \(change)")
            XCTAssertEqual(page.applyButton, button)
            await page.apply(button)
            XCTAssertEqual(lab.main.submissions, [button.operation])
            XCTAssertTrue(lab.extra.submissions.isEmpty)
            try lab.settle(button.operation)
            XCTAssertEqual(page.state, .applied)
        }
    }

    /// The list is there. Name, picture and deletion need nothing else.
    @MainActor
    func testThePageDoesNotWaitForTheAIChoices() async throws {
        for asking in [true, false] {
            let lab = try Lab()
            for link in [lab.main, lab.extra] {
                link.operations.picker = nil
                link.operations.refreshing = asking
                link.onChange?()
            }
            let page = try lab.open()
            XCTAssertNotNil(page.reviewButton)
            page.rename("Studio")
            let button = try XCTUnwrap(page.applyButton)
            await page.apply(button)
            XCTAssertEqual(lab.main.submissions, [button.operation])
            XCTAssertTrue(lab.extra.submissions.isEmpty)
        }
    }

    /// The first assistant carries the change out. The one it is about can be
    /// off, or not have started.
    @MainActor
    func testAnAssistantThatIsOffCanBeRenamedAndDeletedThroughTheFirstOne() async throws {
        for (state, deletes) in [(ComputerDirectory.State.off, false), (.off, true), (.failed, false), (.failed, true)] {
            let lab = try Lab()
            lab.extra.state = .offline(since: .distantPast)
            lab.extra.operations = .init()
            try lab.roster(state: state)
            let page = try lab.open()
            let button: AssistantSettingsModel.Button
            if deletes {
                button = try lab.verify(page)
                XCTAssertEqual(button.operation.action, .delete(confirmedName: "Café"))
            } else {
                page.rename("Studio")
                button = try XCTUnwrap(page.applyButton)
                XCTAssertEqual(button.operation.action, .edit(name: "Studio", character: nil))
            }
            await page.apply(button)
            XCTAssertEqual(lab.main.submissions, [button.operation])
            XCTAssertEqual(button.operation.target, lab.identity)
            XCTAssertTrue(lab.extra.submissions.isEmpty)
            XCTAssertEqual(page.state, .waiting)
            try lab.settle(button.operation)
            XCTAssertEqual(page.state, .applied)
            XCTAssertEqual(page.takeCompletion()?.operation, button.operation)
        }
    }

    @MainActor
    func testAComputerRenamedMeanwhileDoesNotHideWhatHappenedToAChange() async throws {
        let lab = try Lab()
        let page = try lab.open()
        page.rename("Studio")
        let button = try XCTUnwrap(page.applyButton)
        await page.apply(button)
        try lab.roster(computer: "New name")
        XCTAssertNotEqual(page.state, .applied)
        try lab.settle(button.operation)
        try lab.roster(revision: 9, name: "Studio", computer: "New name")
        XCTAssertEqual(page.state, .applied)
        XCTAssertEqual(lab.main.submissions, [button.operation])
    }

    @MainActor
    func testAnAssistantThatIsOffStillNeedsAFirstAssistantThatAnswers() throws {
        for change in 0...2 {
            let lab = try Lab()
            lab.extra.operations = .init()
            try lab.roster(state: .off)
            XCTAssertNotNil(lab.scope)
            switch change {
            case 0: lab.main.state = .offline(since: .distantPast); lab.main.onChange?()
            case 1: lab.main.operations.access = nil; lab.main.onChange?()
            default: try lab.roster(state: .off, primaryState: .off)
            }
            XCTAssertNil(lab.scope)
        }
    }

    @MainActor
    func testDenialAndLateReplyCannotApproveAnotherPrompt() throws {
        let lab = try Lab()
        let page = try lab.open()
        let first = try lab.start(page)
        first.finish(false)
        XCTAssertTrue(first.cancelled)
        XCTAssertEqual(page.state, .denied)
        XCTAssertNil(page.applyButton)
        let verify = try XCTUnwrap(page.verificationButton)
        page.authenticate(verify)
        XCTAssertEqual(lab.checks.count, 2)
        first.finish(true)
        XCTAssertNil(page.applyButton)
        let second = try XCTUnwrap(lab.checks.last)
        XCTAssertFalse(second === first)
        second.finish(true)
        XCTAssertNotNil(page.applyButton)
        second.finish(true)
        XCTAssertNil(page.applyButton)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    /// Not "you couldn't be identified": that would come again and again.
    @MainActor
    func testWithoutAPasscodeThePageSaysSoAndAsksOnceThereIsOne() throws {
        let lab = try Lab()
        lab.hasPasscode = false
        let page = try lab.open()
        page.reviewDeletion(try XCTUnwrap(page.reviewButton))
        page.authenticate(try XCTUnwrap(page.verificationButton))
        XCTAssertEqual(page.state, .noPasscode)
        XCTAssertEqual(lab.checks.last?.name, "", "iOS was asked although it can't check")
        XCTAssertNil(page.applyButton)
        lab.hasPasscode = true
        page.authenticate(try XCTUnwrap(page.verificationButton))
        XCTAssertEqual(page.state, .authenticating)
        lab.checks.last?.finish(true)
        XCTAssertNotNil(page.applyButton)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testDuplicateVerificationTapCancelsPendingAuthorization() throws {
        let lab = try Lab()
        let page = try lab.open()
        page.reviewDeletion(try XCTUnwrap(page.reviewButton))
        let check = try XCTUnwrap(page.verificationButton)
        page.authenticate(check)
        page.authenticate(check)
        XCTAssertEqual(lab.checks.count, 1)
        XCTAssertTrue(try XCTUnwrap(lab.checks.first).cancelled)
        lab.checks.first?.finish(true)
        XCTAssertNil(page.applyButton)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testSystemInactivityAllowsReplyButOnlyActiveNamedConfirmationSendsOnce() async throws {
        let lab = try Lab()
        let page = try lab.open()
        let check = try lab.start(page)
        page.activityChanged(active: false, background: false)
        check.finish(true)
        XCTAssertNil(page.applyButton)
        page.activityChanged(active: true, background: false)
        XCTAssertTrue(check.cancelled)
        XCTAssertEqual(page.state, .confirmed)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        let button = try XCTUnwrap(page.applyButton)
        XCTAssertEqual(button.operation.action, .delete(confirmedName: "Café"))
        XCTAssertEqual(button.operation.target, lab.identity)
        XCTAssertEqual(button.operation.computer, lab.main.key)
        XCTAssertEqual(button.operation.revision, 8)
        await page.apply(button)
        await page.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
        XCTAssertTrue(lab.main.retries.isEmpty)
        XCTAssertTrue(lab.extra.submissions.isEmpty)
        XCTAssertEqual(page.state, .waiting)
        XCTAssertNil(page.takeCompletion())
        try lab.settle(button.operation)
        XCTAssertEqual(page.state, .applied)
        XCTAssertEqual(page.takeCompletion()?.result.target, lab.identity)
        XCTAssertNil(page.takeCompletion())
        XCTAssertEqual(lab.store.target, page.scope.origin.chat)
    }

    @MainActor
    func testCancellationDismissalBackgroundAndSupersessionAtBothStages() async throws {
        for authorized in [false, true] {
            for change in 0...3 {
                let lab = try Lab()
                let page = try lab.open()
                let check = try lab.start(page)
                if authorized { check.finish(true) }
                let button = page.applyButton
                switch change {
                case 0: page.cancelReview()
                case 1: page.close()
                case 2:
                    page.activityChanged(active: false, background: true)
                    page.activityChanged(active: true, background: false)
                default: _ = try lab.open()
                }
                XCTAssertTrue(check.cancelled)
                check.finish(true)
                if let button { await page.apply(button) }
                XCTAssertNil(page.applyButton)
                XCTAssertTrue(lab.main.submissions.isEmpty)
            }
        }
    }

    @MainActor
    func testAuthAndFinalGestureRecheckSelectionEpochWipeReadingAndDisplayBytes() async throws {
        for authorized in [false, true] {
            for change in 0...14 {
                let lab = try Lab()
                let page = try lab.open()
                let check = try lab.start(page)
                if authorized { check.finish(true) }
                let button = page.applyButton
                switch change {
                case 0: lab.select(lab.main); lab.select(lab.extra)
                case 1: lab.main.renewAccess(epoch: 2)
                case 2: lab.extra.renewAccess(epoch: 2)
                case 3: lab.main.scope.wipe += 1
                case 4: lab.extra.scope.wipe += 1
                case 5: lab.main.renewAccess()
                case 6: lab.extra.generation += 1
                case 7: try lab.roster(revision: 9)
                case 8: try lab.roster(name: "Cafe\u{301}")
                case 9: try lab.roster(character: .mango)
                case 10: try lab.roster(computer: "Changed")
                case 11:
                    let next = try AssistantIdentity(id: lab.identity.id, generation: "new", key: lab.extra.key)
                    lab.extra.operations.picker = try lab.extra.snapshot(target: next)
                    try lab.roster(replacement: next)
                case 12:
                    try lab.roster(replacement: AssistantIdentity(id: lab.identity.id, generation: "second", key: nil))
                case 13: lab.main.operations.access = nil
                default: lab.main.generation += 1
                }
                if !authorized { check.finish(true) }
                if let button { await page.apply(button) }
                XCTAssertNil(page.applyButton, "change \(change)")
                XCTAssertTrue(lab.main.submissions.isEmpty)
                XCTAssertTrue(lab.main.retries.isEmpty)
            }
        }
    }

    @MainActor
    func testBusySlotAndEnrollmentInvalidateConfirmation() async throws {
        let lab = try Lab()
        let page = try lab.open()
        let button = try lab.verify(page)
        lab.main.operations.enrolling = lab.identity
        page.reconcile()
        XCTAssertEqual(page.state, .busy)
        lab.main.operations.enrolling = nil
        await page.apply(button)
        XCTAssertNil(page.applyButton)
        lab.main.operations.refreshing = true
        XCTAssertNil(page.reviewButton)
        lab.main.operations.refreshing = false
        lab.main.operations.pending = try AssistantOperation(operationID: "occupied", computer: lab.main.key,
            target: lab.main.identity, revision: 8, action: .create(name: "New", character: .hugo, choice: nil))
        XCTAssertEqual(page.state, .busy)
        XCTAssertTrue(lab.main.submissions.isEmpty)
    }

    @MainActor
    func testStopFailureAndOtherNegativeReceiptsNeverCompleteOrResubmit() async throws {
        for code in [AssistantOperationResult.Code.stopFailed, .restartFirst, .stale, .failed, .busy, .revoked, .expired] {
            let lab = try Lab()
            let (page, operation) = try await lab.submit()
            try lab.settle(operation, code: code)
            XCTAssertEqual(page.state, .rejected(code))
            XCTAssertNil(page.takeCompletion())
            XCTAssertNil(page.applyButton)
            XCTAssertNil(page.reviewButton)
            XCTAssertEqual(lab.main.submissions, [operation])
            XCTAssertTrue(lab.main.retries.isEmpty)
        }
    }

    /// The sentence for it says that nothing was deleted: only for a deletion.
    @MainActor
    func testARenameTheComputerCouldNotStopForIsBusy() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submitRename("Garden")
        try lab.settle(operation, code: .stopFailed)
        XCTAssertEqual(page.state, .rejected(.busy))
        XCTAssertNil(page.takeCompletion())
        XCTAssertNil(page.applyButton)
        let other = try Lab()
        let (deletion, delete) = try await other.submit()
        try other.settle(delete, code: .stopFailed)
        XCTAssertEqual(deletion.state, .rejected(.stopFailed))
    }

    /// Another computer's chat can't be opened: this one's assistants can
    /// still be renamed and deleted.
    @MainActor
    func testUnreadableChatOfAnotherComputerDoesNotStopAChange() async throws {
        let lab = try Lab(broken: .additional(LinkSecretKey(bytes: Array(repeating: 9, count: 32)).publicKey))
        XCTAssertFalse(lab.store.stateKnown)
        let (page, operation) = try await lab.submit()
        try lab.settle(operation)
        XCTAssertEqual(lab.main.submissions, [operation])
        XCTAssertEqual(page.state, .applied)
    }

    /// The computer refused a choice of another AI. Name and picture can
    /// still be changed.
    @MainActor
    func testPageOpensAfterARefusedAIChoice() throws {
        let lab = try Lab()
        func answer(_ action: AssistantOperation.Action, to target: AssistantIdentity, revision: Int64?) throws -> AssistantOperationResult {
            try AssistantOperationResult(for: AssistantOperation(operationID: "last", computer: lab.main.key, target: target,
                                                                 revision: revision, action: action), code: .revoked)
        }
        let choice = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
        let pick = try AssistantOperation.Action.pick(.init(basis: String(repeating: "a", count: 64), selection: choice))
        lab.extra.operations.receipt = try answer(pick, to: lab.identity, revision: nil)
        lab.main.operations.receipt = try answer(pick, to: lab.main.identity, revision: nil)
        XCTAssertNotNil(lab.scope)
        lab.main.operations.receipt = try answer(.edit(name: "New", character: nil), to: lab.identity, revision: 8)
        XCTAssertNil(lab.scope)
    }

    /// A newer computer can name a state or a character this app has never heard of.
    @MainActor
    func testListStaysReadableWithDidNotStartAndUnknownWords() throws {
        let lab = try Lab()
        func shown() throws -> AssistantPanel.Row {
            let panel = AssistantPanel(assistants: lab.store.assistants, selected: lab.store.target,
                                       computers: lab.store.pairedComputers)
            return try XCTUnwrap(panel.sections.first?.rows.last)
        }
        try lab.roster(state: .failed)
        XCTAssertEqual(try shown().state, .failed)
        XCTAssertEqual(try shown().portrait, .tofu)
        let known = try XCTUnwrap(lab.main.operations.directory).json.encoded()
        let newer = known.replacingOccurrences(of: #""failed""#, with: #""resting""#)
            .replacingOccurrences(of: #""tofu""#, with: #""fox""#)
        lab.main.operations.directory = try ComputerDirectory(json: LinkJSON.parse(newer, maximumBytes: 24_000))
        lab.main.onChange?()
        let row = try shown()
        XCTAssertEqual(row.name, "Café")
        XCTAssertEqual(row.state, .off)
        XCTAssertNil(row.portrait)
        // It can still be renamed. Its own picture is not offered, the free ones are.
        let page = try lab.open()
        XCTAssertEqual(page.choices, page.free)
        XCTAssertTrue(page.free.contains(.tofu))
        page.rename("Desk")
        XCTAssertTrue(page.nameAvailable)
        XCTAssertNil(page.nameProblem)
    }

    @MainActor
    func testAdmissionStoppedTaskMissingRowAndLostAccessProveNothing() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        XCTAssertNil(page.takeCompletion())
        try lab.roster(state: .off)
        XCTAssertNil(page.takeCompletion())
        lab.main.operations.pending = nil
        try lab.roster(revision: 9, missing: true)
        XCTAssertEqual(page.state, .unconfirmed)
        XCTAssertNil(page.takeCompletion())
        lab.main.operations.access = nil
        XCTAssertNil(page.takeCompletion())
        lab.main.renewAccess()
        let main = lab.main
        lab.select(main)
        let status = try lab.open()
        XCTAssertEqual(status.state, .readOnly)
        XCTAssertNil(status.applyButton)
        XCTAssertNil(status.reviewButton)
        XCTAssertEqual(main.submissions, [operation])
        XCTAssertTrue(main.retries.isEmpty)
    }

    @MainActor
    func testRejectionBeforePublicationDoesNotInventAnotherOperation() async throws {
        let lab = try Lab()
        lab.main.accepts = false
        let page = try lab.open()
        let button = try lab.verify(page)
        await page.apply(button)
        XCTAssertEqual(page.state, .unconfirmed)
        XCTAssertNil(page.takeCompletion())
        lab.main.accepts = true
        let reopened = try lab.open()
        XCTAssertNil(reopened.reviewButton)
        XCTAssertNil(reopened.applyButton)
        await reopened.apply(button)
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertTrue(lab.main.retries.isEmpty)
    }

    @MainActor
    func testWrongIDActionGenerationComputerAndOwnerCannotSettle() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        let replacement = try AssistantIdentity(id: lab.identity.id, generation: "third", key: lab.extra.key)
        let foreign = try AssistantIdentity(id: lab.identity.id, generation: "second", key: lab.main.key)
        let id = operation.operationID
        let wrong = try [
            AssistantOperation(operationID: "different", computer: lab.main.key, target: lab.identity,
                               revision: 8, action: operation.action),
            AssistantOperation(operationID: id, computer: lab.main.key, target: lab.identity,
                               revision: 8, action: .edit(name: "Other", character: nil)),
            AssistantOperation(operationID: id, computer: lab.main.key, target: replacement,
                               revision: 8, action: operation.action),
            AssistantOperation(operationID: id, computer: lab.extra.key, target: foreign,
                               revision: 8, action: operation.action)
        ]
        for stale in wrong {
            try lab.settle(stale)
            XCTAssertEqual(page.state, .unconfirmed)
            XCTAssertNil(page.takeCompletion())
        }
        let earlier = try AssistantOperation(operationID: id, computer: lab.main.key, target: lab.identity,
                                             revision: 7, action: operation.action)
        lab.main.operations.receipt = try AssistantOperationResult(for: earlier, code: .applied, revision: 8)
        XCTAssertNil(page.takeCompletion())
        try lab.settle(operation)
        lab.main.renewAccess(epoch: 2)
        XCTAssertNil(page.takeCompletion())
        XCTAssertNil(page.applyButton)
    }

    @MainActor
    func testReentrantReplacementAtSubmissionCannotTakeEvenCorrelatedReply() async throws {
        let lab = try Lab()
        let page = try lab.open()
        let button = try lab.verify(page)
        let publish = lab.main.onChange
        lab.main.onChange = { [weak lab] in
            guard let lab else { return }
            lab.main.onChange = publish
            lab.extra.generation += 1
            publish?()
        }
        await page.apply(button)
        try lab.settle(button.operation)
        XCTAssertNil(page.takeCompletion())
        await page.apply(button)
        XCTAssertEqual(lab.main.submissions, [button.operation])
        XCTAssertTrue(lab.main.retries.isEmpty)
    }

    @MainActor
    func testOverlappingConfirmationsAndFurtherRecoveryUseOneOperation() async throws {
        let lab = try Lab()
        let page = try lab.open()
        let button = try lab.verify(page)
        async let first: Void = page.apply(button)
        async let second: Void = page.apply(button)
        _ = await (first, second)
        XCTAssertEqual(lab.main.submissions, [button.operation])
        lab.main.operations.retryable = true
        let retry = try lab.verify(page)
        await page.apply(retry)
        XCTAssertNil(page.reviewButton)
        let reopened = try lab.open()
        await reopened.apply(retry)
        XCTAssertEqual(lab.main.retries, [button.operation.operationID])
        let next = try lab.verify(reopened)
        XCTAssertEqual(next.operation, button.operation)
        await reopened.apply(next)
        XCTAssertEqual(lab.checks.count, 3)
        XCTAssertEqual(lab.main.retries, Array(repeating: button.operation.operationID, count: 2))
        XCTAssertEqual(lab.main.submissions, [button.operation])
    }

    @MainActor
    func testAppliedReplyWithConflictingReplacementDirectoryStaysUnconfirmed() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        try lab.settle(operation)
        let replacement = try AssistantIdentity(id: lab.identity.id, generation: "later", key: lab.extra.key)
        try lab.roster(revision: 9, replacement: replacement)
        XCTAssertEqual(page.state, .unconfirmed)
        XCTAssertNil(page.takeCompletion())
    }

    /// The computer refuses a change for the old number of its list, also
    /// when it had made it before. Only its newest list can tell.
    @MainActor
    func testARefusalForTheOldListGoesByTheNewList() async throws {
        for deletes in [true, false] {
            let expected: [AssistantSettingsModel.State] = [.found, .unchanged, deletes ? .found : .rejected(.stale),
                                                            .rejected(.stale)]
            for index in expected.indices {
                let lab = try Lab()
                let (page, operation) = deletes ? try await lab.submit() : try await lab.submitRename("Studio")
                try lab.settle(operation, code: .stale)
                lab.main.operations.refreshing = true
                XCTAssertEqual(page.state, .waiting, "the new list is on its way")
                lab.main.operations.refreshing = false
                let recreated = try AssistantIdentity(id: lab.identity.id, generation: "third", key: nil)
                switch (index, deletes) {
                case (0, true): try lab.roster(revision: 9, missing: true)
                case (0, false): try lab.roster(revision: 9, name: "Studio")
                case (1, _): try lab.roster(revision: 9)
                case (2, true): try lab.roster(revision: 10, replacement: recreated)
                case (2, false): try lab.roster(revision: 9, name: "Notes")
                default: break // No list came.
                }
                XCTAssertEqual(page.state, expected[index], "\(deletes) \(index)")
                XCTAssertNil(page.takeCompletion())
                XCTAssertNil(page.applyButton)
                XCTAssertNil(page.reviewButton)
            }
        }
    }

    /// Asked for again later, the stored answer can be older than the list.
    @MainActor
    func testAnAnswerOlderThanTheListStillConfirms() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        try lab.settle(operation)
        try lab.roster(revision: 12, missing: true)
        XCTAssertEqual(page.state, .applied)
        XCTAssertEqual(page.takeCompletion()?.operation, operation)
    }

    /// The page of an assistant whose earlier change is unconfirmed can be
    /// used as soon as the computer has answered, without opening it again.
    @MainActor
    func testAPageBlockedByAnOvertakenChangeOpensWithTheAnswer() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        page.close()
        try lab.roster(revision: 9)
        let reopened = try lab.open()
        XCTAssertEqual(reopened.state, .readOnly)
        XCTAssertNil(reopened.reviewButton)
        try lab.settle(operation, code: .stale)
        try lab.roster(revision: 9)
        reopened.reconcile()
        XCTAssertEqual(reopened.state, .editing)
        XCTAssertNotNil(reopened.reviewButton)
    }

    /// The computer couldn't say what became of the new name. The next visit
    /// starts anew, also after something else was changed.
    @MainActor
    func testAnUncertainChangeIsNotConfirmedAndDoesNotStopTheNextOne() async throws {
        for later in [false, true] {
            let lab = try Lab()
            let (page, operation) = try await lab.submitRename("Studio")
            lab.main.operations.pending = nil
            lab.main.operations.unsure = operation
            lab.main.onChange?()
            XCTAssertEqual(page.state, .unconfirmed)
            XCTAssertNil(page.applyButton)
            XCTAssertNil(page.takeCompletion())
            page.close()
            if later {
                let other = try AssistantOperation(operationID: "other", computer: lab.main.key, target: lab.main.identity,
                                                   revision: 8, action: .create(name: "New", character: .hugo, choice: nil))
                lab.main.operations.unsure = nil
                lab.main.operations.receipt = try AssistantOperationResult(for: other, code: .nameTaken)
                lab.main.onChange?()
            }
            let next = try lab.open()
            XCTAssertEqual(next.state, .editing)
            next.rename("Notes")
            XCTAssertEqual(next.applyButton?.retry, false)
            XCTAssertEqual(lab.main.submissions, [operation])
        }
    }

    /// A finished change has nothing to do with this page either once
    /// something else was changed.
    @MainActor
    func testAPageOpensAfterAFinishedChangeAndAnotherOne() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submitRename("Studio")
        try lab.settle(operation)
        try lab.roster(revision: 9, name: "Studio")
        XCTAssertNotNil(page.takeCompletion())
        page.close()
        let other = try AssistantOperation(operationID: "other", computer: lab.main.key, target: lab.main.identity,
                                           revision: 9, action: .create(name: "New", character: .hugo, choice: nil))
        lab.main.operations.receipt = try AssistantOperationResult(for: other, code: .nameTaken)
        lab.main.onChange?()
        XCTAssertEqual(try lab.open().state, .editing)
    }

    @MainActor
    func testLostDeletionNeedsFreshReviewAndCheckForExactRetry() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        lab.main.operations.access = nil
        XCTAssertEqual(page.state, .unconfirmed)
        lab.main.renewAccess()
        lab.main.operations.retryable = true
        XCTAssertNil(page.reviewButton)
        let resumed = try lab.open()
        XCTAssertNil(resumed.applyButton)
        XCTAssertEqual(resumed.state, .unconfirmed)
        try lab.start(resumed).finish(false)
        XCTAssertTrue(lab.main.retries.isEmpty)
        resumed.cancelReview()
        let final = try lab.verify(resumed)
        XCTAssertTrue(final.retry)
        XCTAssertEqual(final.operation, operation)
        XCTAssertEqual(lab.checks.count, 3)
        XCTAssertTrue(lab.main.retries.isEmpty)
        await resumed.apply(final)
        await resumed.apply(final)
        XCTAssertNil(resumed.reviewButton)
        XCTAssertNil(resumed.takeCompletion())
        XCTAssertEqual(lab.main.submissions, [operation])
        XCTAssertEqual(lab.main.retries, [operation.operationID])
        try lab.settle(operation)
        try lab.roster(revision: 9, missing: true)
        XCTAssertEqual(resumed.takeCompletion()?.operation, operation)
    }

    @MainActor
    func testRetryRechecksPendingBytesAndRetryabilityAtFinalGesture() async throws {
        for change in 0...3 {
            let lab = try Lab()
            let (page, operation) = try await lab.submit()
            lab.main.operations.retryable = true
            let retry = try lab.verify(page)
            switch change {
            case 0:
                lab.main.operations.pending = try AssistantOperation(operationID: operation.operationID,
                    computer: lab.main.key, target: lab.identity, revision: 8,
                    action: .delete(confirmedName: "Cafe\u{301}"))
            case 1: lab.main.operations.retryable = false
            case 2: lab.main.renewAccess()
            default: lab.main.operations.pending = nil
            }
            await page.apply(retry)
            XCTAssertTrue(lab.main.retries.isEmpty)
            XCTAssertEqual(lab.main.submissions, [operation])
            XCTAssertNil(page.takeCompletion())
        }
    }

    @MainActor
    func testRestartOnlyRecoversJournalAndNeverAuthentication() async throws {
        let lab = try Lab()
        let (page, operation) = try await lab.submit()
        page.close()
        try lab.restart(operation)
        let resumed = try lab.open()
        XCTAssertTrue(resumed.hasRequest)
        XCTAssertNil(resumed.applyButton)
        XCTAssertNil(resumed.verificationButton)
        XCTAssertEqual(lab.checks.count, 1)
        XCTAssertTrue(lab.main.retries.isEmpty)
        let retry = try lab.verify(resumed)
        XCTAssertEqual(lab.checks.count, 2)
        XCTAssertTrue(retry.retry)
        await resumed.apply(retry)
        XCTAssertEqual(lab.main.submissions, [operation])
        XCTAssertEqual(lab.main.retries, [operation.operationID])
    }

    @MainActor
    func testKnownJournalEntryUnderAnotherWipeOrPairingCannotAcquireRetry() async throws {
        for change in 0...3 {
            let lab = try Lab()
            let (page, operation) = try await lab.submit()
            page.close()
            switch change {
            case 0: lab.main.renewAccess(epoch: 2)
            case 1: lab.main.scope.wipe += 1; lab.main.renewAccess()
            case 2: lab.extra.renewAccess(epoch: 2)
            default: lab.extra.scope.wipe += 1; lab.extra.renewAccess()
            }
            lab.main.operations.retryable = true
            lab.main.onChange?()
            let reopened = try lab.open()
            // The change belongs to the first assistant's pairing alone.
            guard change < 2 else {
                XCTAssertEqual(reopened.state, .unconfirmed)
                XCTAssertEqual(reopened.reviewButton?.operation, operation)
                continue
            }
            XCTAssertEqual(reopened.state, .readOnly)
            XCTAssertNil(reopened.reviewButton)
            XCTAssertNil(reopened.applyButton)
            XCTAssertEqual(lab.main.submissions, [operation])
            XCTAssertTrue(lab.main.retries.isEmpty)
        }
    }

    @MainActor
    func testRestartMissingOrReplacedTargetAndChangedRevisionAreReadOnly() async throws {
        for change in 0...2 {
            let lab = try Lab()
            let (page, operation) = try await lab.submit()
            page.close()
            try lab.restart(operation)
            switch change {
            case 0:
                try lab.roster(revision: 9, missing: true)
                lab.select(lab.main)
            case 1:
                let replacement = try AssistantIdentity(id: lab.identity.id, generation: "third", key: lab.extra.key)
                lab.extra.operations.picker = try lab.extra.snapshot(target: replacement)
                try lab.roster(replacement: replacement)
            default: try lab.roster(revision: 9)
            }
            let resumed = try lab.open()
            XCTAssertEqual(resumed.state, .readOnly)
            XCTAssertNil(resumed.reviewButton)
            XCTAssertNil(resumed.applyButton)
            XCTAssertNil(resumed.takeCompletion())
            XCTAssertEqual(lab.checks.count, 1)
            XCTAssertTrue(lab.main.retries.isEmpty)
        }
    }

    @MainActor
    func testRestartEditKeepsOriginalBytesAndUsesOnlyExplicitRetry() async throws {
        let lab = try Lab()
        let edit = try AssistantOperation(operationID: "edit-before-restart", computer: lab.main.key,
            target: lab.identity, revision: 8, action: .edit(name: "Field", character: .mango))
        try lab.restart(edit)
        let page = try lab.open()
        page.rename("Changed")
        page.select(.hugo)
        XCTAssertEqual(page.name, "Field")
        XCTAssertEqual(page.character, .mango)
        XCTAssertNil(page.reviewButton)
        let retry = try XCTUnwrap(page.applyButton)
        XCTAssertTrue(retry.retry)
        XCTAssertEqual(retry.operation, edit)
        XCTAssertTrue(lab.main.retries.isEmpty)
        await page.apply(retry)
        await page.apply(retry)
        XCTAssertEqual(lab.main.retries, [edit.operationID])
        XCTAssertTrue(lab.main.submissions.isEmpty)
        XCTAssertTrue(lab.checks.isEmpty)
    }
}
