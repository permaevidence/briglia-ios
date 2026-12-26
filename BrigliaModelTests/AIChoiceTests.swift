import BrigliaLink
import XCTest

final class AIChoiceTests: XCTestCase {
    @MainActor private func draft(_ store: AppStore) throws -> AIChoiceDraft {
        let entry = try XCTUnwrap(AIChoiceEntry(store: store))
        let draft = AIChoiceDraft(context: try XCTUnwrap(entry.context), request: entry.request)
        draft.visible = true
        return draft
    }

    @MainActor private func routed(_ main: AIChoiceLink, _ extra: AIChoiceLink) -> AppStore {
        let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(extra.key)] },
            open: { slot in .init(link: slot == .legacy ? main : extra) },
            association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
        return AppStore(link: AssistantLinkRouter(factory: factory), isLive: true)
    }

    @MainActor
    func testExactEffortsAndDuplicateApplyOnIndependentExtra() async throws {
        let main = try AIChoiceLink()
        let extra = try AIChoiceLink(extra: true)
        let store = routed(main, extra)
        XCTAssertTrue(store.selectChat(store.captureChat(extra.id)))
        let editor = try draft(store)
        XCTAssertEqual(editor.model?.efforts, [PickerEffort.none, .xhigh])
        XCTAssertNil(editor.candidate(in: store))
        editor.selectEffort(.high)
        XCTAssertEqual(editor.effort, .xhigh)
        editor.selectModel("large")
        XCTAssertEqual(editor.model?.efforts, [.minimal, .max])
        XCTAssertEqual(editor.effort, .minimal)
        editor.selectEffort(.max)
        let displayed = try XCTUnwrap(editor.candidate(in: store))
        XCTAssertEqual(displayed.selection, try PickerSelection(provider: "chatgpt", model: "large", effort: .max))
        XCTAssertTrue(extra.submissions.isEmpty)
        await editor.apply(displayed, in: store, operationID: "pick")
        await editor.apply(displayed, in: store, operationID: "duplicate")
        XCTAssertTrue(main.submissions.isEmpty)
        XCTAssertEqual(extra.submissions.count, 1)
        let op = try XCTUnwrap(extra.submissions.first)
        XCTAssertEqual(op.target, extra.identity)
        XCTAssertEqual(op.computer, main.key)
        XCTAssertEqual(op.action, .pick(displayed))
        XCTAssertEqual(op.operationID, "pick")
        XCTAssertNil(try draft(store).candidate(in: store))
        extra.renewAccess()
        extra.operations.pending = nil
        extra.operations.receipt = try AssistantOperationResult(for: op, code: .applied)
        XCTAssertEqual(editor.request?.status(in: extra.operations), .applied)
        XCTAssertNil(editor.context.current(in: store))
    }

    /// A choice that waits is shown under the model's name, like the one in use.
    @MainActor
    func testAWaitingChoiceIsShownUnderTheNameOfItsModel() throws {
        let snapshot = try XCTUnwrap(try AIChoiceLink().operations.picker)
        let listed = AIChoiceLabel(try PickerSelection(provider: "chatgpt", model: "large", effort: .max), in: snapshot)
        XCTAssertEqual(listed.model, "Large")
        XCTAssertEqual(listed.effort, .max)
        let typed = try PickerSelection(provider: "openrouter", model: "org/new", effort: .medium, host: .automatic)
        XCTAssertEqual(AIChoiceLabel(typed, in: snapshot).model, "org/new")
    }

    @MainActor
    func testSelectionSwitchAndReturnInvalidateOriginalGesture() async throws {
        let main = try AIChoiceLink()
        let extra = try AIChoiceLink(extra: true)
        let store = routed(main, extra)
        let original = try XCTUnwrap(store.target)
        let editor = try draft(store)
        editor.selectModel("large")
        let displayed = try XCTUnwrap(editor.candidate(in: store))
        XCTAssertTrue(store.selectChat(store.captureChat(extra.id)))
        XCTAssertNil(editor.candidate(in: store))
        XCTAssertTrue(store.selectChat(original))
        await editor.apply(displayed, in: store, operationID: "old")
        XCTAssertTrue(main.submissions.isEmpty)
        XCTAssertTrue(extra.submissions.isEmpty)
        XCTAssertEqual(editor.rejection, .stale)
    }

    @MainActor
    func testWipeReplacedAccessBasisGenerationAndHiddenSheetFailClosed() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        for replacement in 0...6 {
            link.operations.picker = try link.snapshot()
            link.renewAccess()
            link.onChange?()
            let editor = try draft(store)
            editor.selectModel("large")
            let displayed = try XCTUnwrap(editor.candidate(in: store))
            switch replacement {
            case 0: link.renewAccess()
            case 1: link.operations.picker = try link.snapshot(basis: "b")
            case 2:
                let new = try AssistantIdentity(id: "default", generation: "next", key: link.key)
                link.operations.picker = try link.snapshot(target: new)
            case 3: link.generation += 1
            case 4: link.scope.wipe += 1
            case 5: link.scope.device = "other"
            default: editor.visible = false
            }
            XCTAssertNil(editor.candidate(in: store))
            await editor.apply(displayed, in: store, operationID: "old")
        }
        XCTAssertTrue(link.submissions.isEmpty)
    }

    @MainActor
    func testAnOpenChoiceMovesToTheNewListAndIsSentOnlyFromThere() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let first = AIChoiceDraft(context: try XCTUnwrap(AIChoiceEntry(store: store)?.context))
        first.visible = true
        first.selectModel("large")
        first.selectEffort(.max)
        let old = try XCTUnwrap(first.candidate(in: store))
        link.renewAccess()
        link.operations.picker = try link.snapshot(basis: "b")
        await first.apply(old, in: store)
        XCTAssertTrue(link.submissions.isEmpty)
        let fresh = try XCTUnwrap(AIChoiceEntry(store: store)?.context)
        XCTAssertTrue(fresh.follows(first.context))
        let next = first.renewed(on: fresh)
        XCTAssertFalse(next.changed)
        let choice = try XCTUnwrap(next.candidate(in: store))
        XCTAssertEqual(choice.selection, old.selection)
        XCTAssertEqual(choice.basis, String(repeating: "b", count: 64))
        // The model is gone: what is in use now is shown, and that is said.
        let small = link.providers[0].models[0]
        let smaller = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: small.id, effort: .none, models: [small])
        link.operations.picker = try PickerSnapshot(context: fresh.snapshot.context, providers: [smaller], active: "chatgpt")
        let last = next.renewed(on: try XCTUnwrap(AIChoiceEntry(store: store)?.context))
        XCTAssertTrue(last.changed)
        XCTAssertEqual(last.modelID, "small")
        XCTAssertNil(last.candidate(in: store))
        XCTAssertTrue(link.submissions.isEmpty)
    }

    @MainActor
    func testAnUntouchedChoiceShowsWhatIsInUseAndAHostIsLookedUpAgain() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let first = AIChoiceDraft(context: try XCTUnwrap(AIChoiceEntry(store: store)?.context))
        let basis = first.context.snapshot.context
        link.operations.picker = try PickerSnapshot(context: basis, providers: link.providers, active: "openrouter")
        let draft = first.renewed(on: try XCTUnwrap(AIChoiceEntry(store: store)?.context))
        XCTAssertEqual(draft.provider?.id, "openrouter")
        XCTAssertFalse(draft.changed)
        draft.visible = true
        func answer(_ draft: AIChoiceDraft) async throws {
            let lookup = try XCTUnwrap(draft.lookup)
            await draft.ask(lookup, in: store)
            link.finish(try PickerHosts(query: lookup.query, model: link.providers[1].models[0], rows: []))
            draft.observe(link.operations)
        }
        try await answer(draft)
        draft.selectHost(.automatic)
        XCTAssertNotNil(draft.candidate(in: store))
        // Two newer lists before the hosts answer, and one answer that fails.
        var next = draft
        for _ in 0..<2 {
            link.renewAccess()
            link.operations.hosts = nil
            next = next.renewed(on: try XCTUnwrap(AIChoiceEntry(store: store)?.context))
            XCTAssertNil(next.candidate(in: store))
        }
        next.timeout(try XCTUnwrap(next.lookup))
        XCTAssertEqual(next.hosts, .failed)
        next.lookUpAgain()
        try await answer(next)
        XCTAssertEqual(next.host, .automatic)
        XCTAssertFalse(next.changed)
        XCTAssertNotNil(next.candidate(in: store))
    }

    @MainActor
    func testLegacyAndMissingAuthorityNeverExposeAChoice() throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let picker = link.operations.picker
        link.operations.picker = nil
        link.legacy.loaded = true
        link.legacy.route.model = "current"
        link.legacy.route.effort = "unknown"
        let legacy = try XCTUnwrap(AIChoiceEntry(store: store))
        XCTAssertNil(legacy.context)
        XCTAssertEqual(legacy.label?.model, "current")
        XCTAssertNil(legacy.label?.effort)
        link.legacy.route.model = "https://example.invalid"
        XCTAssertNil(AIChoiceEntry(store: store)?.label)
        link.operations.picker = picker
        link.operations.access = nil
        XCTAssertNil(AIChoiceEntry(store: store)?.context)
        link.renewAccess()
        link.scope.wipe += 1
        link.onChange?()
        XCTAssertNil(AIChoiceEntry(store: store)?.context)
        link.recording = true
        XCTAssertNil(AIChoiceEntry(store: store))
        link.recording = false
        link.state = .disconnected
        link.onChange?()
        XCTAssertNil(AIChoiceEntry(store: store))
        XCTAssertTrue(link.queries.isEmpty && link.submissions.isEmpty)
    }

    @MainActor
    func testInactiveModelRequiresItsOwnSuccessfulProposal() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectProvider("openrouter")
        let first = try XCTUnwrap(editor.lookup)
        await editor.ask(first, in: store)
        let firstRows = try PickerHosts(query: first.query, model: link.providers[1].models[0], rows: [])
        link.finish(firstRows)
        editor.observe(link.operations)
        XCTAssertEqual(editor.hostChoices, [.automatic, .preset])
        XCTAssertEqual(editor.candidate(in: store)?.selection.host, .preset)
        editor.selectModel("a/next")
        let next = try XCTUnwrap(editor.lookup)
        await editor.ask(next, in: store)
        XCTAssertEqual(link.queries.map(\.model), ["a/first", "a/next"])
        link.finish(firstRows)
        editor.observe(link.operations)
        XCTAssertEqual(editor.hosts, .failed)
        XCTAssertNil(editor.candidate(in: store))
        editor.resetProposal()
        let retry = try XCTUnwrap(editor.lookup)
        await editor.ask(retry, in: store)
        let company = try PickerHosts.Row(slug: "two", name: "Two", degraded: true)
        let rows = try PickerHosts(query: retry.query, model: link.providers[1].models[1], rows: [company])
        link.finish(rows)
        editor.observe(link.operations)
        XCTAssertEqual(editor.hostChoices, [.automatic, .remembered, .company("two")])
        XCTAssertEqual(editor.host, .remembered)
        editor.selectHost(.automatic)
        XCTAssertEqual(editor.candidate(in: store)?.selection.host, .automatic)
        editor.selectHost(.company("two"))
        let displayed = try XCTUnwrap(editor.candidate(in: store))
        XCTAssertEqual(displayed.selection.effort, .high)
        XCTAssertEqual(displayed.selection.host, .company("two"))
        link.finish(firstRows) // changed after rendering, before Apply
        await editor.apply(displayed, in: store, operationID: "stale")
        XCTAssertTrue(link.submissions.isEmpty)
    }

    @MainActor
    func testHostErrorTimeoutAndContradictoryEffortsCannotApply() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectProvider("openrouter")
        for reason in [PickerHosts.Failure.unavailable, .timeout, .stale, .invalid] {
            editor.resetProposal()
            let ticket = try XCTUnwrap(editor.lookup)
            await editor.ask(ticket, in: store)
            link.finish(PickerHosts(query: ticket.query, failure: reason))
            editor.observe(link.operations)
            XCTAssertEqual(editor.hosts, reason == .stale ? .stale : .failed)
            XCTAssertNil(editor.candidate(in: store))
        }
        editor.resetProposal()
        let ticket = try XCTUnwrap(editor.lookup)
        await editor.ask(ticket, in: store)
        let wrong = try PickerModel(id: ticket.query.model, label: "First", efforts: [.max],
                                    defaultEffort: .max, host: .automatic)
        link.finish(try PickerHosts(query: ticket.query, model: wrong, rows: []))
        editor.observe(link.operations)
        XCTAssertEqual(editor.hosts, .failed)
        XCTAssertNil(editor.candidate(in: store))
        editor.resetProposal()
        let silent = try XCTUnwrap(editor.lookup)
        await editor.ask(silent, in: store)
        editor.timeout(silent)
        XCTAssertEqual(editor.hosts, .failed)
        XCTAssertTrue(link.submissions.isEmpty)
    }

    /// Something was in the computer's way for a moment, and nothing is wrong: the page asks once more by itself. What
    /// was chosen on it stays.
    @MainActor
    func testHostsMissingInOneAnswerAreAskedForOnceMore() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        func answer(_ listing: (PickerHostQuery) throws -> PickerHosts?) async throws {
            let ticket = try XCTUnwrap(editor.lookup)
            await editor.ask(ticket, in: store)
            link.finish(try listing(ticket.query))
            editor.observe(link.operations)
        }
        let model = link.providers[1].models[1]
        editor.selectProvider("openrouter")
        editor.selectModel(model.id)
        editor.selectEffort(.low)
        let first = try XCTUnwrap(editor.lookup)
        try await answer { _ in nil }
        XCTAssertEqual(editor.hosts, .loading, "one answer without them is shown as an error")
        XCTAssertNotEqual(editor.lookup, first)
        await editor.ask(first, in: store)
        XCTAssertEqual(link.queries.count, 1)
        try await answer { try PickerHosts(query: $0, model: model, rows: []) }
        XCTAssertEqual(link.queries.map(\.model), [model.id, model.id])
        XCTAssertEqual(editor.effort, .low)
        XCTAssertEqual(editor.candidate(in: store)?.selection.effort, .low)

        // Exactly once. After that the person decides.
        editor.lookUpAgain()
        try await answer { _ in nil }
        let last = try XCTUnwrap(editor.lookup)
        try await answer { _ in nil }
        XCTAssertEqual(editor.hosts, .failed)
        XCTAssertEqual(editor.lookup, last)
        await editor.ask(last, in: store)
        XCTAssertEqual(link.queries.count, 4)
        XCTAssertEqual(editor.effort, .low)

        // Not after something else was chosen, and not once the page is closed.
        editor.lookUpAgain()
        try await answer { _ in nil }
        let left = try XCTUnwrap(editor.lookup)
        editor.selectProvider("chatgpt")
        await editor.ask(left, in: store)
        XCTAssertNil(editor.lookup)
        editor.selectProvider("openrouter")
        try await answer { _ in nil }
        editor.visible = false
        await editor.ask(try XCTUnwrap(editor.lookup), in: store)
        XCTAssertEqual(link.queries.count, 6)
        XCTAssertTrue(link.submissions.isEmpty)
    }

    /// Nobody answered in all the time there is: that is no reason to wait as long again.
    @MainActor
    func testHostsThatNeverCameAreNotAskedForOnceMore() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectProvider("openrouter")
        await editor.ask(try XCTUnwrap(editor.lookup), in: store)
        editor.observe(link.operations)
        link.operations.lookingUp = nil
        editor.observe(link.operations)
        XCTAssertEqual(editor.hosts, .failed)
        XCTAssertEqual(link.queries.count, 1)
    }

    @MainActor
    func testCustomModelUsesOnlyLiveMatchingResultAndWholeChoice() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectProvider("openrouter")
        editor.enterModel("bad?id")
        XCTAssertNil(editor.lookup)
        editor.enterModel("org/old")
        let old = try XCTUnwrap(editor.lookup)
        editor.enterModel("org/new")
        await editor.ask(old, in: store)
        XCTAssertTrue(link.queries.isEmpty)
        let ticket = try XCTUnwrap(editor.lookup)
        let row = try PickerModel(id: "org/new", label: "New", efforts: [.medium], defaultEffort: .medium,
                                  host: .automatic)
        let listing = try PickerHosts(query: ticket.query, model: row, rows: [])
        link.finish(listing)
        editor.observe(link.operations)
        XCTAssertNil(editor.candidate(in: store))
        await editor.ask(ticket, in: store)
        XCTAssertEqual(link.queries, [ticket.query])
        link.finish(listing)
        editor.observe(link.operations)
        let value = try XCTUnwrap(editor.candidate(in: store))
        // The field writes its text once more when the keyboard closes.
        editor.enterModel("org/new")
        XCTAssertEqual(editor.candidate(in: store), value, "the same ID gave up the choice")
        XCTAssertEqual(value.selection, try PickerSelection(provider: "openrouter", model: "org/new",
                                                           effort: .medium, host: .automatic))
        await editor.apply(value, in: store, operationID: "custom")
        XCTAssertEqual(link.submissions.map(\.action), [.pick(value)])
    }

    @MainActor
    func testPendingSettlementRequiresMatchingOperationAndSelection() async throws {
        let link = try AIChoiceLink()
        link.state = .working(step: "", since: .distantPast)
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectModel("large")
        let choice = try XCTUnwrap(editor.candidate(in: store))
        await editor.apply(choice, in: store, operationID: "ours")
        let request = try XCTUnwrap(editor.request)
        XCTAssertEqual(request.status(in: link.operations), .sending)
        link.operations.pending = nil
        link.renewAccess()
        let other = try AssistantOperation(operationID: "another", computer: link.computer, target: link.identity,
                                           revision: nil, action: .pick(choice))
        link.operations.receipt = try AssistantOperationResult(for: other, code: .applied)
        XCTAssertEqual(request.status(in: link.operations), .unconfirmed)
        link.operations.receipt = try AssistantOperationResult(for: request.operation, code: .pending)
        link.operations.deferred = request.operation
        link.operations.picker = nil
        link.operations.refreshing = true
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        link.operations.picker = try link.snapshot()
        link.operations.refreshing = false
        XCTAssertEqual(request.status(in: link.operations), .pending)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        let reopened = try draft(store)
        XCTAssertNil(reopened.candidate(in: store))
        let updated = await store.sendAIIntent(.refresh, from: reopened.context)
        XCTAssertTrue(updated)
        XCTAssertEqual(link.refreshes, 1)
        link.operations.picker = try link.snapshot(change: .init(operationID: "another", status: .applied,
                                                                  selection: choice.selection))
        XCTAssertEqual(request.status(in: link.operations), .pending)
        let wrong = try PickerSelection(provider: "chatgpt", model: "large", effort: .max)
        link.operations.picker = try link.snapshot(change: .init(operationID: "ours", status: .applied, selection: wrong))
        XCTAssertEqual(request.status(in: link.operations), .unconfirmed)
        link.operations.deferred = nil
        for status in [PickerSnapshot.Change.Status.stale, .failed, .applied] {
            link.operations.picker = try link.snapshot(basis: "b", change: .init(operationID: "ours", status: status,
                                                                                  selection: choice.selection))
            XCTAssertEqual(request.status(in: link.operations), AIChoiceRequest.Status(status))
        }
        XCTAssertEqual(link.submissions.count, 1)
    }

    @MainActor
    func testRemotePendingNeverSettlesFromSomeOtherOperation() throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let value = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
        link.operations.picker = try link.snapshot(change: .init(operationID: "one", status: .pending, selection: value))
        let editor = try draft(store)
        editor.selectModel("large")
        XCTAssertNil(editor.candidate(in: store))
        XCTAssertEqual(editor.context.pendingStatus(in: link.operations), .pending)
        link.renewAccess()
        link.operations.picker = try link.snapshot(change: .init(operationID: "two", status: .applied, selection: value))
        XCTAssertEqual(editor.context.pendingStatus(in: link.operations), .unconfirmed)
        link.operations.picker = try link.snapshot(change: .init(operationID: "one", status: .failed, selection: value))
        XCTAssertEqual(editor.context.pendingStatus(in: link.operations), .failed)
        XCTAssertNil(editor.candidate(in: store))
    }

    @MainActor
    func testSameIDWrongTargetAndDifferentComputerCannotSupplyAuthority() async throws {
        let extra = try AIChoiceLink(extra: true)
        let store = AppStore(link: extra, isLive: true)
        let editor = try draft(store)
        editor.selectModel("large")
        let value = try XCTUnwrap(editor.candidate(in: store))
        let key = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let basis = try PickerBasis(computer: key, target: extra.identity, basis: value.basis)
        extra.operations.picker = try PickerSnapshot(context: basis, providers: extra.providers, active: "chatgpt")
        XCTAssertNil(editor.context.reading(in: store))
        XCTAssertNil(editor.candidate(in: store))
        extra.operations.picker = try extra.snapshot()
        await editor.apply(value, in: store, operationID: "id")
        let request = try XCTUnwrap(editor.request)
        extra.operations.pending = nil
        let other = try AssistantOperation(operationID: "id", computer: key, target: extra.identity,
                                           revision: nil, action: .pick(value))
        extra.operations.receipt = try AssistantOperationResult(for: other, code: .applied)
        XCTAssertEqual(request.status(in: extra.operations), .unconfirmed)
        extra.operations.receipt = try AssistantOperationResult(for: request.operation, code: .stale)
        XCTAssertEqual(request.status(in: extra.operations), .stale)
        extra.renewAccess(epoch: 2)
        XCTAssertEqual(request.status(in: extra.operations), .unconfirmed)
    }

    @MainActor
    func testRetryCanOnlyRecoverOriginalUnansweredPick() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectModel("large")
        let value = try XCTUnwrap(editor.candidate(in: store))
        await editor.apply(value, in: store, operationID: "one")
        let recover = AssistantDesk.Intent.retry(operationID: "one")
        XCTAssertFalse(editor.context.permits(recover, in: store))
        link.operations.retryable = true
        XCTAssertFalse(editor.context.permits(.retry(operationID: "other"), in: store))
        let sent = await store.sendAIIntent(recover, from: editor.context)
        XCTAssertTrue(sent)
        XCTAssertEqual(link.retries, ["one"])
        link.operations.deferred = link.operations.pending
        link.operations.pending = nil
        XCTAssertFalse(editor.context.permits(recover, in: store))
        XCTAssertEqual(link.submissions.count, 1)
    }

    @MainActor
    func testOlderButtonDoesNotSubmitNewerEffortOrReusePreviousReceipt() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectModel("large")
        let displayed = try XCTUnwrap(editor.candidate(in: store))
        let old = try AssistantOperation(operationID: "previous", computer: link.computer, target: link.identity,
                                         revision: nil, action: .pick(displayed))
        link.operations.receipt = try AssistantOperationResult(for: old, code: .failed)
        XCTAssertNil(AIChoiceEntry(store: store)?.status)
        editor.selectEffort(.max)
        XCTAssertNotEqual(editor.candidate(in: store), displayed)
        await editor.apply(displayed, in: store, operationID: "button")
        XCTAssertEqual(editor.rejection, .stale)
        XCTAssertTrue(link.submissions.isEmpty)
    }

    @MainActor
    func testRefusedSubmissionDoesNotBecomeSuccess() async throws {
        let link = try AIChoiceLink()
        let store = AppStore(link: link, isLive: true)
        let editor = try draft(store)
        editor.selectModel("large")
        let value = try XCTUnwrap(editor.candidate(in: store))
        link.accepts = false
        await editor.apply(value, in: store, operationID: "failed")
        XCTAssertEqual(editor.rejection, .failed)
        XCTAssertTrue(link.submissions.isEmpty)
        XCTAssertNil(editor.candidate(in: store))
    }

    @MainActor
    func testCreationReturnsChoiceToFormAndCannotPickOnMain() async throws {
        let main = try AIChoiceLink()
        let extra = try AIChoiceLink(extra: true)
        let store = routed(main, extra)
        let target = try XCTUnwrap(store.target)
        XCTAssertTrue(store.selectChat(store.captureChat(extra.id)))
        let access = try XCTUnwrap(main.operations.access)
        let row = try ComputerDirectory.Entry(identity: main.identity, character: .bree, name: "Main", state: .free)
        main.operations.directory = try ComputerDirectory(computer: main.key, revision: 5, name: "Computer",
                                                          reason: nil, entries: [row])
        XCTAssertNil(AIChoiceContext.creation(main: target, using: access, revision: 4, in: store))
        let context = try XCTUnwrap(AIChoiceContext.creation(main: target, using: access, revision: 5, in: store))
        let editor = AIChoiceDraft(context: context)
        editor.visible = true
        editor.selectModel("large")
        let value = try XCTUnwrap(editor.candidate(in: store))
        await editor.apply(value, in: store, operationID: "never")
        let result = try XCTUnwrap(editor.chooseForCreation(value, in: store))
        XCTAssertEqual(result.choice, value)
        XCTAssertTrue(result.valid(in: store))
        XCTAssertNil(editor.chooseForCreation(value, in: store))
        main.renewAccess()
        XCTAssertFalse(result.valid(in: store))
        XCTAssertTrue(main.submissions.isEmpty && extra.submissions.isEmpty)
        XCTAssertEqual(store.currentID, extra.id)
    }
}

extension AIChoiceTests {
    private final class PickerReturnDefaults: UserDefaults {
        override func data(forKey key: String) -> Data? { nil }
        override func stringArray(forKey key: String) -> [String]? { nil }
        override func object(forKey key: String) -> Any? { nil }
        override func set(_ value: Any?, forKey key: String) {}
    }

    @MainActor
    private func returnStore(_ main: AIChoiceLink, work: AIChoiceLink? = nil) throws -> AppStore {
        let defaults = try XCTUnwrap(PickerReturnDefaults(suiteName: UUID().uuidString))
        guard let work else { return AppStore(link: main, isLive: true, updateDefaults: defaults) }
        let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(work.key)] },
            open: { slot in .init(link: slot == .legacy ? main : work) },
            association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
        return AppStore(link: AssistantLinkRouter(factory: factory), isLive: true, updateDefaults: defaults)
    }

    @MainActor
    private func returnTrigger(_ store: AppStore) -> AIChoiceRefresh.Trigger? {
        guard let entry = AIChoiceEntry(store: store),
              let row = AssistantPanel(assistants: store.assistants, selected: store.target,
                                       computers: store.pairedComputers).current else { return nil }
        return AIChoiceRefresh.Trigger(entry, row: row, in: store)
    }

    /// Start at the pending receipt. Only AssistantDesk can clear the deferred pick.
    private final class PickerReturnJournal: AssistantOperationStore {
        private var value: AssistantJournal
        private var now: Int64 = 0

        init(_ work: AIChoiceLink, operation: AssistantOperation) throws {
            value = AssistantJournal(owner: try XCTUnwrap(work.operations.access).owner)
            try value.bind(operation.computer, operation.target)
            value.deferred = operation
            value.receipt = try AssistantOperationResult(for: operation, code: .pending)
        }

        func bindAssistant(_ identity: AssistantIdentity, computer: LinkPublicKey, device: LinkPublicKey) throws {
            throw AssistantJournal.Failure.invalid
        }

        func boundAssistants(device: LinkPublicKey) throws -> Set<String> { [] }

        func assistantJournal(_ owner: AssistantJournal.Owner) throws -> AssistantJournal {
            guard owner == value.owner else { throw AssistantJournal.Failure.invalid }
            return value
        }

        func saveAssistantJournal(_ journal: AssistantJournal) throws {
            guard journal.owner == value.owner else { throw AssistantJournal.Failure.invalid }
            value = journal
        }

        func publish(_ snapshot: PickerSnapshot, to work: AIChoiceLink) throws {
            var desk = AssistantDesk()
            desk.restore(value)
            desk.refresh()
            work.operations = desk.report
            work.onChange?()
            now += RemoteDesk.askSpacingMilliseconds
            let id = "ad.picker-\(now)"
            let request = try XCTUnwrap(desk.next(.picker, now: now, id: id))
            let state = try ControlMessage(.state, [
                .init("id", .string(id)), .init("v", .integer(1)),
                .init("sections", .object([.init("providers", .object([]))]))
            ])
            let reply = try AssistantDiscovery.adding(snapshot, to: state, for: request)
            XCTAssertTrue(desk.take(reply, from: work.key, now: now, store: self))
            XCTAssertEqual(desk.report.picker, snapshot)
            XCTAssertFalse(desk.report.refreshing)
            work.operations = desk.report
            work.onChange?()
        }
    }

    @MainActor
    func testAIPickerReturnOffscreenWorkReadsOnceAndSettlesOnlyMatchingChoice() async throws {
        let main = try AIChoiceLink()
        let work = try AIChoiceLink(extra: true)
        main.state = .working(step: "", since: .distantPast)
        work.state = main.state
        let target = try AssistantIdentity(id: "work", generation: "second", key: work.key)
        work.operations.picker = try work.snapshot(target: target)
        func roster(_ state: ComputerDirectory.State) throws {
            main.operations.directory = try ComputerDirectory(computer: main.key, revision: 1, name: "Computer",
                reason: nil, entries: [
                    .init(identity: main.identity, character: .bree, name: "Main", state: .working),
                    .init(identity: target, character: .ginger, name: "Work", state: state)
                ])
            main.onChange?()
        }
        try roster(.working)
        let store = try returnStore(main, work: work)
        let chat = try XCTUnwrap(store.captureChat(work.id))
        XCTAssertTrue(store.selectChat(chat))
        let editor = try draft(store)
        editor.selectProvider("openrouter")
        editor.selectModel("a/next")
        let lookup = try XCTUnwrap(editor.lookup)
        await editor.ask(lookup, in: store)
        let company = try PickerHosts.Row(slug: "two", name: "Two", degraded: false)
        work.finish(try PickerHosts(query: lookup.query, model: work.providers[1].models[1], rows: [company]))
        editor.observe(work.operations)
        editor.selectEffort(.low)
        editor.selectHost(.company("two"))
        let choice = try XCTUnwrap(editor.candidate(in: store))
        XCTAssertEqual(choice.selection, try PickerSelection(provider: "openrouter", model: "a/next",
                                                             effort: .low, host: .company("two")))
        await editor.apply(choice, in: store, operationID: "work-pick")
        let operation = try XCTUnwrap(work.submissions.first)
        XCTAssertEqual(operation.target, target)
        let journal = try PickerReturnJournal(work, operation: operation)
        let pending = try PickerSnapshot.Change(operationID: operation.operationID, status: .pending,
                                                selection: choice.selection)
        try journal.publish(work.snapshot(target: target, change: pending), to: work)
        let refresh = AIChoiceRefresh()
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(work.refreshes, 0)
        XCTAssertTrue(store.selectChat(store.captureChat(main.id)))
        work.state = .idle
        work.onChange?()
        try roster(.free)
        XCTAssertNil(returnTrigger(store))
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.model, "Small")
        XCTAssertEqual(work.refreshes, 0)

        XCTAssertTrue(store.selectChat(chat))
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(work.refreshes, 1)
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.model, "Small")
        XCTAssertTrue(try draft(store).locked)
        work.operations.picker = nil
        work.operations.refreshing = true
        work.onChange?()
        XCTAssertNil(returnTrigger(store))
        try journal.publish(work.snapshot(basis: "b", target: target, change: pending), to: work)
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        let unrelated = try PickerSnapshot.Change(operationID: "other", status: .applied, selection: choice.selection)
        try journal.publish(work.snapshot(target: target, change: unrelated), to: work)
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        let wrong = try PickerSelection(provider: "openrouter", model: "a/next", effort: .low, host: .automatic)
        try journal.publish(work.snapshot(target: target, change: .init(operationID: operation.operationID,
                            status: .applied, selection: wrong)), to: work)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .unconfirmed)
        XCTAssertEqual(work.operations.deferred, operation)
        XCTAssertTrue(try draft(store).locked)
        XCTAssertNil(returnTrigger(store))

        let model = try PickerModel(id: "a/next", label: "Next", efforts: [.low, .high], defaultEffort: .high,
                                    host: .company("two"))
        let provider = try PickerProvider(id: "openrouter", label: "OpenRouter", model: model.id, effort: .low,
                                          models: [work.providers[1].models[0], model])
        let applied = try PickerSnapshot(context: work.snapshot(basis: "c", target: target).context,
            providers: [work.providers[0], provider], active: provider.id,
            change: .init(operationID: operation.operationID, status: .applied, selection: choice.selection))
        try journal.publish(applied, to: work)
        XCTAssertNil(work.operations.deferred)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .applied)
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.model, "Next")
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.effort, .low)
        XCTAssertNil(returnTrigger(store))
        XCTAssertEqual(work.refreshes, 1)
        XCTAssertEqual(work.submissions, [operation])
        XCTAssertTrue(work.retries.isEmpty)
        XCTAssertTrue(store.selectChat(store.captureChat(main.id)))
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.model, "Small")
        XCTAssertNil(AIChoiceEntry(store: store)?.status)
        XCTAssertEqual(main.refreshes, 0)
        XCTAssertTrue(main.submissions.isEmpty && main.retries.isEmpty && main.queries.isEmpty)
    }

    @MainActor
    func testAIPickerReturnPendingArrivesAfterReadyWithoutAnotherStateChange() async throws {
        let work = try AIChoiceLink(extra: true)
        work.state = .working(step: "", since: .distantPast)
        let store = try returnStore(work)
        let editor = try draft(store)
        editor.selectModel("large")
        let choice = try XCTUnwrap(editor.candidate(in: store))
        await editor.apply(choice, in: store, operationID: "late")
        let operation = try XCTUnwrap(work.submissions.first)
        work.state = .idle
        work.onChange?()
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .sending)
        XCTAssertNil(returnTrigger(store))
        let journal = try PickerReturnJournal(work, operation: operation)
        try journal.publish(work.snapshot(), to: work)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        let refresh = AIChoiceRefresh()
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        try journal.publish(work.snapshot(change: .init(operationID: "late", status: .pending,
                                                        selection: choice.selection)), to: work)
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(work.refreshes, 1)
        XCTAssertTrue(try draft(store).locked)
        try journal.publish(work.snapshot(change: .init(operationID: "late", status: .failed,
                                                        selection: choice.selection)), to: work)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .failed)
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.model, "Small")
        XCTAssertNil(returnTrigger(store))
        XCTAssertEqual(work.submissions, [operation])
        XCTAssertTrue(work.retries.isEmpty)
    }

    @MainActor
    func testAIPickerReturnRecordingAndVisibleWorkingToReady() async throws {
        let link = try AIChoiceLink()
        let store = try returnStore(link)
        let selection = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
        link.operations.picker = try link.snapshot(change: .init(operationID: "remote", status: .pending,
                                                                  selection: selection))
        link.state = .working(step: "", since: .distantPast)
        link.onChange?()
        let before = try XCTUnwrap(returnTrigger(store))
        link.recording = true
        link.state = .idle
        link.onChange?()
        XCTAssertNil(AIChoiceEntry(store: store))
        XCTAssertNil(returnTrigger(store))
        await AIChoiceRefresh().observe(before, in: store)
        XCTAssertEqual(link.refreshes, 0)
        link.recording = false
        link.onChange?()
        let refresh = AIChoiceRefresh()
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(link.refreshes, 1)

        link.state = .working(step: "", since: .distantPast)
        link.onChange?()
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(link.refreshes, 1)
        link.state = .idle
        link.onChange?()
        await refresh.observe(try XCTUnwrap(returnTrigger(store)), in: store)
        XCTAssertEqual(link.refreshes, 2)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        link.operations.picker = nil
        link.legacy.loaded = true
        link.legacy.route.model = "legacy"
        link.onChange?()
        XCTAssertEqual(AIChoiceEntry(store: store)?.label?.model, "legacy")
        XCTAssertNil(returnTrigger(store))
        XCTAssertTrue(link.submissions.isEmpty && link.retries.isEmpty)
    }

    @MainActor
    func testAIPickerReturnRejectsOldVisitReplacedReadingAndRevocation() async throws {
        let main = try AIChoiceLink()
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(main, work: work)
        let selection = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
        let pending = try PickerSnapshot.Change(operationID: "same", status: .pending, selection: selection)
        main.operations.picker = try main.snapshot(change: pending)
        work.operations.picker = try work.snapshot(change: pending)
        let chat = try XCTUnwrap(store.captureChat(work.id))
        XCTAssertTrue(store.selectChat(chat))
        let refresh = AIChoiceRefresh()
        let old = try XCTUnwrap(returnTrigger(store))
        XCTAssertTrue(store.selectChat(store.captureChat(main.id)))
        XCTAssertNotNil(returnTrigger(store))
        await refresh.observe(old, in: store)
        XCTAssertTrue(store.selectChat(chat))
        await refresh.observe(old, in: store)
        let ready = try XCTUnwrap(returnTrigger(store))
        work.state = .working(step: "", since: .distantPast)
        work.onChange?()
        await refresh.observe(ready, in: store)
        work.state = .idle
        let replacement = try AssistantIdentity(id: "work", generation: "replacement", key: work.key)
        main.operations.directory = try ComputerDirectory(computer: main.key, revision: 2, name: "Computer",
            reason: nil, entries: [
                .init(identity: main.identity, character: .bree, name: "Main", state: .free),
                .init(identity: replacement, character: .ginger, name: "Work", state: .free)
            ])
        main.onChange?()
        XCTAssertNil(returnTrigger(store))
        await refresh.observe(ready, in: store)
        main.operations.directory = nil
        main.onChange?()
        let previous = try XCTUnwrap(returnTrigger(store))
        work.renewAccess()
        await refresh.observe(previous, in: store)
        let oldPairing = try XCTUnwrap(returnTrigger(store))
        work.renewAccess(epoch: 2)
        await refresh.observe(oldPairing, in: store)
        let revoked = try XCTUnwrap(returnTrigger(store))
        let operation = try AssistantOperation(operationID: "other", computer: work.computer, target: work.identity,
            revision: nil, action: .pick(.init(basis: String(repeating: "a", count: 64), selection: selection)))
        work.operations.receipt = try AssistantOperationResult(for: operation, code: .revoked)
        XCTAssertNil(returnTrigger(store))
        await refresh.observe(revoked, in: store)
        work.operations.access = nil
        await refresh.observe(revoked, in: store)
        XCTAssertEqual(main.refreshes, 0)
        XCTAssertEqual(work.refreshes, 0)
        XCTAssertTrue(main.submissions.isEmpty && work.submissions.isEmpty)
        XCTAssertTrue(main.retries.isEmpty && work.retries.isEmpty)
    }

    @MainActor
    func testAIPickerReturnLeavesBusyDeskAloneAndDoesNotRepeatRefusedRead() async throws {
        let main = try AIChoiceLink()
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(main, work: work)
        let selection = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
        let pending = try PickerSnapshot.Change(operationID: "remote", status: .pending, selection: selection)
        let snapshot = try main.snapshot(change: pending)
        main.operations.picker = snapshot
        let refresh = AIChoiceRefresh()
        let trigger = try XCTUnwrap(returnTrigger(store))
        let free = main.operations
        for busy in 0...4 {
            main.operations = free
            switch busy {
            case 0: main.operations.refreshing = true
            case 1: main.operations.lookingUp = try PickerHostQuery(context: snapshot.context, model: "a/next")
            case 2: main.operations.enrolling = work.identity
            case 3:
                let unpaired = try AssistantIdentity(id: "new", generation: "second", key: nil)
                main.operations.directory = try ComputerDirectory(computer: main.key, revision: 1, name: "Computer",
                    reason: nil, entries: [
                        .init(identity: main.identity, character: .bree, name: "Main", state: .free),
                        .init(identity: unpaired, character: .ginger, name: "New", state: .free)
                    ])
            default:
                main.operations.pending = try AssistantOperation(operationID: "edit", computer: main.key,
                    target: main.identity, revision: 1, action: .edit(name: "New", character: nil))
            }
            let original = main.operations
            XCTAssertNil(returnTrigger(store))
            await refresh.observe(trigger, in: store)
            XCTAssertTrue(main.operations == original)
        }
        main.operations = free
        main.accepts = false
        await refresh.observe(trigger, in: store)
        main.accepts = true
        await refresh.observe(trigger, in: store)
        XCTAssertEqual(main.refreshes, 0)
        XCTAssertEqual(AIChoiceEntry(store: store)?.status, .pending)
        XCTAssertTrue(main.submissions.isEmpty && main.retries.isEmpty && main.queries.isEmpty)
    }
}

// The line above the message field while the app comes back.
extension AIChoiceTests {
    /// The app's own desk behind the link. Its connection ends and comes
    /// back, and the computer answers second by second.
    private final class Comeback: AssistantOperationStore {
        private let link: AIChoiceLink
        private var desk = AssistantDesk()
        private var question: ControlMessage?

        init(_ link: AIChoiceLink, change: PickerSnapshot.Change? = nil) throws {
            self.link = link
            var journal = AssistantJournal(owner: try XCTUnwrap(link.operations.access).owner)
            try journal.bind(link.computer, link.identity)
            desk.restore(journal)
            begin()
            try wait(0...0)
            try answer(link.snapshot(change: change), at: 0)
        }

        func bindAssistant(_ identity: AssistantIdentity, computer: LinkPublicKey, device: LinkPublicKey) throws {}
        func boundAssistants(device: LinkPublicKey) throws -> Set<String> { [] }
        func assistantJournal(_ owner: AssistantJournal.Owner) throws -> AssistantJournal { AssistantJournal(owner: owner) }
        func saveAssistantJournal(_ value: AssistantJournal) throws {}

        private func show() {
            link.operations = desk.report
            link.onChange?()
        }

        func end(_ state: AssistantState = .idle) {
            desk.close()
            link.state = state
            show()
        }

        func begin() {
            desk.refresh()
            link.state = .idle
            show()
        }

        func wait(_ seconds: ClosedRange<Int64>, each: () throws -> Void = {}) throws {
            for second in seconds {
                if let next = desk.next(.picker, now: second * 1_000, id: "return.\(second)") {
                    question = next
                }
                show()
                try each()
            }
        }

        /// `picker` nil: the answer has no AI choices.
        func answer(_ picker: PickerSnapshot?, at second: Int64) throws {
            let question = try XCTUnwrap(question)
            let state = try ControlMessage(.state, [
                .init("id", .string(XCTUnwrap(question.requestID))), .init("v", .integer(1)),
                .init("sections", .object([.init("providers", .object([]))])),
            ])
            let message = try picker.map { try AssistantDiscovery.adding($0, to: state, for: question) } ?? state
            XCTAssertTrue(desk.take(message, from: link.key, now: second * 1_000, store: self))
            show()
        }

        /// The computer runs a version without AI choices now.
        func older() {
            desk.computer(ignoresQuestions: false, hasNoList: true)
            show()
        }
    }

    /// The line as the chat shows it, one look after the other.
    @MainActor
    private final class Line {
        let store: AppStore
        var line = AIChoiceLine()
        /// Every text it showed, without repetitions.
        private(set) var texts: [String] = []
        private(set) var opened: [AIChoiceEntry] = []

        init(_ store: AppStore) { self.store = store }

        @discardableResult
        func look() -> AIChoiceEntry? {
            guard let entry = AIChoiceEntry(store: store, after: line.last) else { return nil }
            XCTAssertFalse(entry.refreshing, "the loading sign was shown")
            if line.follow(entry) { opened.append(entry) }
            let text = entry.label?.model ?? "none"
            if texts.last != text { texts.append(text) }
            return entry
        }

        func tap() throws {
            let entry = try XCTUnwrap(look())
            if line.tap(entry) { opened.append(entry) }
        }
    }

    private func large(_ link: AIChoiceLink) throws -> PickerSnapshot {
        let old = link.providers[0]
        let provider = try PickerProvider(id: old.id, label: old.label, model: "large", effort: .max, models: old.models)
        return try PickerSnapshot(context: link.snapshot(basis: "b").context, providers: [provider], active: old.id)
    }

    /// The settings name the model in another way: it would be seen.
    private func settings(_ model: String, on link: AIChoiceLink) {
        link.legacy.loaded = true
        link.legacy.route.model = model
        link.onChange?()
    }

    @MainActor
    func testTheAIStaysAsItWasWhenTheAppComesBack() throws {
        let selection = try PickerSelection(provider: "chatgpt", model: "large", effort: .max)
        for away: Int64 in [1, 5, 60] {
            let work = try AIChoiceLink(extra: true)
            let store = try returnStore(work)
            let desk = try Comeback(work, change: .init(operationID: "remote", status: .pending, selection: selection))
            settings("provider/small", on: work)
            let line = Line(store)
            let before = try XCTUnwrap(line.look())
            XCTAssertNotNil(before.context)
            XCTAssertEqual(before.status, .pending)

            desk.end()
            let gone = try XCTUnwrap(line.look())
            XCTAssertNil(gone.context)
            XCTAssertNil(gone.request)
            XCTAssertEqual(gone.label, before.label)
            XCTAssertEqual(gone.status, .pending)
            desk.begin()
            try desk.wait(away...(away + 3)) {
                let entry = try XCTUnwrap(line.look())
                XCTAssertNil(entry.context)
                XCTAssertEqual(entry.label, before.label)
                XCTAssertEqual(entry.status, .pending)
            }
            try desk.answer(work.snapshot(), at: away + 3)
            let after = try XCTUnwrap(line.look())
            XCTAssertNotNil(after.context)
            XCTAssertNil(after.status)
            XCTAssertEqual(line.texts, ["Small"])
            XCTAssertEqual(work.refreshes, 0)
            XCTAssertTrue(work.queries.isEmpty && work.submissions.isEmpty && work.retries.isEmpty)
        }
    }

    @MainActor
    func testAnAIChangedMeanwhileIsShownOnceTheComputerSaysSo() throws {
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(work)
        let desk = try Comeback(work)
        let line = Line(store)
        line.look()
        desk.end()
        line.look()
        // The settings come first. On a slow connection the AI choices take
        // longer, and a computer that is busy answers without them.
        settings("provider/large", on: work)
        desk.begin()
        try desk.wait(10...80) { line.look() }
        XCTAssertEqual(line.texts, ["Small"])
        try desk.answer(nil, at: 80)
        line.look()
        try desk.wait(81...150) { line.look() }
        XCTAssertEqual(line.texts, ["Small"])
        try desk.answer(large(work), at: 150)
        let entry = try XCTUnwrap(line.look())
        XCTAssertNotNil(entry.context)
        XCTAssertEqual(entry.label?.effort, .max)
        XCTAssertEqual(line.texts, ["Small", "Large"])
    }

    /// The clear answer that there are none. Then the settings say it.
    @MainActor
    func testAComputerWithoutAIChoicesShowsWhatItsSettingsSay() throws {
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(work)
        let desk = try Comeback(work)
        settings("old", on: work)
        let line = Line(store)
        line.look()
        desk.end()
        line.look()
        desk.begin()
        try desk.wait(10...10) { line.look() }
        XCTAssertEqual(line.texts, ["Small"])
        desk.older()
        XCTAssertEqual(line.look()?.label?.model, "old")
        try desk.answer(nil, at: 11)
        line.look()

        // It follows them, also without a connection, and a tap doesn't wait.
        desk.end()
        settings("newer", on: work)
        let entry = try XCTUnwrap(line.look())
        XCTAssertEqual(entry.label?.model, "newer")
        XCTAssertFalse(entry.waiting)
        desk.begin()
        try desk.wait(20...20) { line.look() }
        XCTAssertEqual(line.texts, ["Small", "old", "newer"])
    }

    @MainActor
    func testTheAIIsNeverKeptForAnotherChat() throws {
        let main = try AIChoiceLink()
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(main, work: work)
        let chat = try XCTUnwrap(store.captureChat(work.id))
        XCTAssertTrue(store.selectChat(chat))
        let desk = try Comeback(work)
        main.operations.access = nil
        main.operations.picker = nil
        main.onChange?()
        let line = Line(store)
        XCTAssertNotNil(line.look()?.context)
        desk.end()
        let kept = try XCTUnwrap(line.look())
        XCTAssertEqual(kept.label?.model, "Small")
        XCTAssertTrue(store.selectChat(store.captureChat(main.id)))
        let other = try XCTUnwrap(AIChoiceEntry(store: store, after: kept))
        XCTAssertEqual(other.anchor.chat.assistant, main.id)
        XCTAssertNil(other.label)
        // Back in the first chat it is another visit.
        XCTAssertTrue(store.selectChat(chat))
        XCTAssertNil(try XCTUnwrap(AIChoiceEntry(store: store, after: kept)).label)

        // Another pairing, a wipe, a removed phone and an erased chat.
        let changes: [(AIChoiceLink) -> Void] = [
            { $0.scope.device = "other" }, { $0.scope.wipe += 1 }, { $0.generation += 1 },
            { $0.state = .disconnected }, { $0.erased = true },
        ]
        for (index, change) in changes.enumerated() {
            let link = try AIChoiceLink(extra: true)
            let store = try returnStore(link)
            let desk = try Comeback(link)
            let line = Line(store)
            XCTAssertNotNil(line.look()?.context)
            desk.end()
            let kept = try XCTUnwrap(line.look())
            XCTAssertEqual(AIChoiceEntry(store: store, after: kept)?.label?.model, "Small")
            change(link)
            link.onChange?()
            XCTAssertNil(AIChoiceEntry(store: store, after: kept)?.label, "change \(index)")
        }
    }

    @MainActor
    func testATapWhileTheAppComesBackOpensThePageOnceTheChoicesAreThere() throws {
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(work)
        let desk = try Comeback(work)
        let line = Line(store)
        try line.tap()
        XCTAssertEqual(line.opened.count, 1)
        desk.end()
        try line.tap()
        desk.begin()
        try desk.wait(10...13) { line.look() }
        XCTAssertEqual(line.opened.count, 1)
        try desk.answer(work.snapshot(), at: 13)
        line.look()
        line.look()
        XCTAssertEqual(line.opened.count, 2)
        XCTAssertNotNil(line.opened.last?.context)

        // Nothing opens by itself after he has left the app again.
        desk.end()
        try line.tap()
        line.line.leave()
        desk.begin()
        try desk.wait(20...20) { line.look() }
        try desk.answer(work.snapshot(), at: 20)
        line.look()
        XCTAssertEqual(line.opened.count, 2)

        // A slow answer: after five seconds the page opens without them.
        desk.end()
        line.look()
        desk.begin()
        try desk.wait(30...30)
        try line.tap()
        try desk.wait(31...34) { line.look() }
        XCTAssertEqual(line.opened.count, 2)
        try desk.wait(35...35) { line.look() }
        XCTAssertEqual(line.opened.count, 3)
        XCTAssertNil(try XCTUnwrap(line.opened.last).context)
        try line.tap()
        XCTAssertEqual(line.opened.count, 4)
    }

    @MainActor
    func testATapIsForgottenInAnotherChat() throws {
        let main = try AIChoiceLink()
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(main, work: work)
        let chat = try XCTUnwrap(store.captureChat(work.id))
        XCTAssertTrue(store.selectChat(chat))
        let desk = try Comeback(work)
        let line = Line(store)
        line.look()
        desk.end()
        try line.tap()
        XCTAssertTrue(store.selectChat(store.captureChat(main.id)))
        line.look()
        XCTAssertTrue(store.selectChat(chat))
        line.look()
        XCTAssertTrue(line.opened.isEmpty)
    }

    /// The header stays as it was for a moment, then it says "Connecting…"
    /// and "Not reachable". From then on the line doesn't look ready either.
    @MainActor
    func testTheLineSaysNoLongerThanTheHeaderThatTheComputerIsThere() throws {
        let work = try AIChoiceLink(extra: true)
        let store = try returnStore(work)
        let desk = try Comeback(work)
        let line = Line(store)
        line.look()
        desk.end()
        XCTAssertEqual(store.assistantPanel.current?.state.silent, false)
        try line.tap()
        XCTAssertTrue(line.opened.isEmpty)
        for state in [AssistantState.connecting, .offline(since: .distantPast)] {
            desk.end(state)
            let entry = try XCTUnwrap(line.look())
            XCTAssertFalse(entry.waiting)
            XCTAssertNil(entry.context)
            XCTAssertEqual(store.assistantPanel.current?.state.silent, true)
        }
        // The page says it, as before. It opened with "Connecting…".
        XCTAssertEqual(line.opened.count, 1)
        XCTAssertEqual(line.texts, ["Small"])
        XCTAssertTrue(AssistantPanel.State.off.silent && AssistantPanel.State.failed.silent)
    }
}
