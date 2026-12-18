import XCTest

/// The app's third slice: between the computer's `state` document and the
/// screens (`RemoteMapping`). Nothing is shown as known before the computer
/// said it; a change of a value is the one command that means it.
final class RemoteMappingTests: XCTestCase {
    private func state(_ settings: RemoteState.Settings? = nil, status: RemoteState.Status? = nil) -> RemoteState {
        var state = RemoteState(id: "x", version: 1)
        state.settings = settings
        state.status = status
        return state
    }

    /// S3-M1. With no document, nothing of the prototype's sample values is
    /// shown as the computer's (no name, no limits, no host).
    func testNoDocumentShowsNothingAsKnown() {
        let settings = RemoteMapping.settings(nil)
        XCTAssertEqual(settings.userName, "")
        XCTAssertEqual(settings.phoneName, "")
        XCTAssertNil(settings.dailyLimit)
        XCTAssertEqual(settings.providerID, "")
        XCTAssertEqual(settings.modelID, "")
        XCTAssertEqual(settings.host, "")
        let view = RemoteMapping.view(RemoteDesk.Report())
        XCTAssertFalse(view.loaded)
        let status = RemoteMapping.status(view, relaysOnline: 1, relaysTotal: 2)
        XCTAssertEqual(status.memoryLimit, 0, "a memory figure is shown before the computer said it")
        XCTAssertEqual(status.spendToday, 0)
        XCTAssertTrue(status.steps.isEmpty)
        XCTAssertEqual(status.relaysOnline, 1)
    }

    /// S3-M2. The document's values reach the settings, `all` included.
    func testDocumentValuesReachTheSettings() {
        var remote = RemoteState.Settings()
        remote.keepSummaries = "all"
        remote.pruneBackground = false
        remote.archiveInline = true
        remote.gptPatch = false
        remote.freeSearch = false
        remote.webResearcher = false
        remote.helpers = false
        remote.voice = "openai"
        remote.updateCheck = false
        remote.yourName = "Ana"
        remote.route = RemoteState.Route(provider: "openrouter", model: "m1", effort: "max")
        let settings = RemoteMapping.settings(state(remote))
        XCTAssertTrue(settings.keepAllSummaries)
        XCTAssertFalse(settings.tidyInBackground)
        XCTAssertTrue(settings.waitForArchiving)
        XCTAssertFalse(settings.gptPatch)
        XCTAssertFalse(settings.freeSearch)
        XCTAssertFalse(settings.webResearcher)
        XCTAssertFalse(settings.helpers)
        XCTAssertEqual(settings.transcription, .openAI)
        XCTAssertFalse(settings.updateNotices)
        XCTAssertEqual(settings.userName, "Ana")
        XCTAssertEqual(settings.providerID, "openrouter")
        XCTAssertEqual(settings.modelID, "m1")
        XCTAssertEqual(settings.effort, .max)
        remote.keepSummaries = "7"
        XCTAssertEqual(RemoteMapping.settings(state(remote)).summariesKept, 7)
    }

    /// S3-M3. One changed value is one command of the computer's table;
    /// values the phone cannot change send nothing.
    func testOneChangeIsOneCommand() {
        let shown = RemoteMapping.settings(state(RemoteState.Settings(keepSummaries: "10", freeSearch: true, helpers: true)))
        var wanted = shown
        wanted.helpers = false
        XCTAssertEqual(RemoteMapping.commands(from: shown, to: wanted), [.helpers(false)])
        wanted = shown
        wanted.keepAllSummaries = true
        XCTAssertEqual(RemoteMapping.commands(from: shown, to: wanted), [.keepSummaries(nil)])
        wanted = shown
        wanted.summariesKept = 12
        XCTAssertEqual(RemoteMapping.commands(from: shown, to: wanted), [.keepSummaries(12)])
        wanted = shown
        wanted.transcription = .openAI
        XCTAssertEqual(RemoteMapping.commands(from: shown, to: wanted), [.transcribeOpenAI])
        wanted = shown
        wanted.phoneName = "Something"
        wanted.dailyLimit = 9
        wanted.notifications = false
        XCTAssertEqual(RemoteMapping.commands(from: shown, to: wanted), [], "a value the phone cannot change was sent")
        wanted = shown
        wanted.userName = "   "
        XCTAssertEqual(RemoteMapping.commands(from: shown, to: wanted), [], "an empty name was sent")
    }

    /// S3-M4. The Status page: steps, background work, waiting changes and
    /// memory from the document; no spending figures.
    func testStatusFromTheDocument() {
        var report = RemoteDesk.Report()
        var status = RemoteState.Status()
        status.working = true
        status.steps = ["Reading the log", "Writing the report"]
        status.background = ["npm test (2 min)"]
        status.waitingSettings = ["Model: m2"]
        status.memory = "📊 Context: 120k/250k (48%)"
        report.state = state(nil, status: status)
        report.stateAt = 1_800_000_000_000
        let view = RemoteMapping.view(report)
        XCTAssertTrue(view.loaded)
        let snapshot = RemoteMapping.status(view, relaysOnline: 2, relaysTotal: 2)
        XCTAssertEqual(snapshot.steps.map(\.label), ["Reading the log", "Writing the report"])
        XCTAssertEqual(snapshot.steps.map(\.isCurrent), [false, true])
        XCTAssertEqual(snapshot.jobs.map(\.title), ["npm test (2 min)"])
        XCTAssertEqual(snapshot.pendingChanges, ["Model: m2"])
        XCTAssertEqual(snapshot.memoryUsed, 120)
        XCTAssertEqual(snapshot.memoryLimit, 250)
        XCTAssertEqual(snapshot.spendToday, 0)
        XCTAssertEqual(snapshot.spendMonth, 0)
    }

    /// S3-M5. What came of a press, in the app's words for the codes; the
    /// computer's lines stay beside them.
    func testPressOutcomes() {
        XCTAssertEqual(RemoteMapping.outcome(.waiting), .waiting)
        XCTAssertEqual(RemoteMapping.outcome(.done(ok: true, code: "applied", lines: ["ok"])), .done(code: "applied", lines: ["ok"]))
        guard case .refused(let code, let text, let lines) = RemoteMapping.outcome(.done(ok: false, code: "stale", lines: ["x"])) else {
            return XCTFail("a refusal read as done")
        }
        XCTAssertEqual(code, "stale")
        XCTAssertEqual(lines, ["x"])
        XCTAssertEqual(text, RemoteMapping.words(for: "stale"))
        XCTAssertNotEqual(RemoteMapping.words(for: "stale"), RemoteMapping.words(for: "unsupported"))
        XCTAssertEqual(RemoteMapping.outcome(.notKnown), .notKnown)
        XCTAssertEqual(RemoteMapping.outcome(.notSent), .notSent)
    }

    /// S3-M6. Only providers the computer has set up are offered to switch to.
    func testOnlyConfiguredProvidersAreOffered() {
        var state = self.state()
        state.providers = [
            RemoteState.Provider(id: "chatgpt", configured: false),
            RemoteState.Provider(id: "openrouter", configured: true, active: true, model: "m1"),
            RemoteState.Provider(id: "opencode", configured: true),
        ]
        XCTAssertEqual(RemoteMapping.providers(state).map(\.id), ["openrouter", "opencode"])
        XCTAssertEqual(RemoteMapping.providers(state).map(\.kind), [.openRouter, .openCode])
    }
}
