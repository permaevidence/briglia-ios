import BrigliaLink
import XCTest

final class UpdateCardTests: XCTestCase {
    private let token = "abcdef0123456789"
    private let admission = "0123456789abcdef0123456789abcdef"
    private let intentID = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    private let legacy = "Briglia 0.2.85 is available. Send /upgrade to install."

    private var json: String {
        """
        {"schema":1,"assistant":"default","token":"\(token)","upgrade_token":"\(admission)","generation":0,
        "cli":{"version":"0.2.84","latest":{"version":"0.2.85","security":"none"},"check":"ok","checked_at":42},
        "app":{"kind":"managed","version":"0.1.4","offer":null,"check":"ok","checked_at":42},
        "active":null,"can_update":false,"can_cancel":false}
        """
    }

    private func status(_ text: String?) throws -> RemoteState.Status {
        var fields = [LinkJSON.Member("update", .string(legacy))]
        if let text { fields.append(.init("updates", try LinkJSON.parse(text, maximumBytes: 4096))) }
        return RemoteState.readStatus(.object(fields))
    }

    private func block() throws -> UpdateBlock { try XCTUnwrap(status(json).updates) }

    private func intent(_ state: String, _ code: String? = nil, outcome: String? = nil) -> UpdateBlock.Intent {
        .init(id: intentID, steps: [.init(kind: .cli, state: state, outcome: code, stepGen: 1)], outcome: outcome)
    }

    func testOptionalExtensionAndLegacyControls() throws {
        let valid = try block()
        XCTAssertEqual(valid.cli.latest?.version, "0.2.85")
        XCTAssertEqual(valid.app.checkedAt, 42)
        XCTAssertEqual(valid.upgradeToken, admission)
        let bad: [(String, String)] = [
            ("\"active\":null,", ""), ("\"checked_at\":42", "\"checked_at\":{}"),
            ("\"schema\":1", "\"schema\":2"), ("\"schema\":1,", ""), ("\"cli\":", "\"not_cli\":"),
            ("\"managed\"", "12"), ("\"active\":null", "\"active\":[]"),
            ("\"checked_at\":42", "\"checked_at\":false"), ("\"can_update\":false", "\"can_update\":1"),
            ("\"none\"", "true"), ("0.2.84", String(repeating: "a", count: 33)),
            (admission, admission.uppercased()), (token + "\"", "abc\""),
            ("\"generation\":0", "\"generation\":\"0\""),
            ("\"offer\":null", "\"offer\":{\"version\":123}"),
            ("\"active\":null", "\"active\":{\"id\":\"bad\",\"steps\":[]}"),
            ("\"active\":null", "\"active\":null,\"padding\":\"" + String(repeating: "x", count: 768) + "\"")
        ]
        for text in [nil, "null", "[]"] + bad.map({ Optional(json.replacingOccurrences(of: $0.0, with: $0.1)) }) {
            let old = try status(text)
            XCTAssertNil(old.updates, text ?? "absent")
            XCTAssertNil(UpdateCard.from(block: old.updates, assistantName: "Bree"))
            XCTAssertEqual(old.update, legacy)
            XCTAssertTrue(RemoteMapping.updateLine(old.update).available)
            XCTAssertEqual(RemoteMapping.updateLine(old.update).text, "Version 0.2.85 is ready to install.")
        }
        XCTAssertEqual(PhoneCommand.upgradeStatus.line, "/upgrade status")
        XCTAssertEqual(PhoneCommand.upgrade.line, "/upgrade")
        let unknown = """
        {"id":"\(intentID)","steps":[{"kind":"cli","state":"future","outcome":"new_code","step_gen":1}],
        "outcome":null,"waiting_for":null}
        """
        let parsed = try status(json.replacingOccurrences(of: "\"active\":null", with: "\"active\":" + unknown))
        XCTAssertEqual(parsed.updates?.active?.steps.first?.outcome, "new_code")
        XCTAssertEqual(UpdateCard.from(block: parsed.updates, assistantName: "Bree")?.headline, "Updating Briglia…")
    }

    private func table(_ language: String) throws -> [String: String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Briglia/\(language).lproj/Localizable.strings"))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
    }

    func testEveryRowInBothLanguages() throws {
        for language in ["en", "it"] {
            let words = try table(language)
            func t(_ key: String) -> String { words[key] ?? "MISSING \(key)" }
            func check(_ input: UpdateBlock, _ headline: String, _ button: UpdateCard.Button?,
                       _ banner: UpdateCard.Style?, detail: String? = nil, confirmation: String? = nil,
                       line: UInt = #line) throws {
                let card = try XCTUnwrap(UpdateCard.from(block: input, assistantName: "Bree", localize: t))
                let expected = try XCTUnwrap(words[headline], headline, line: line)
                if language == "it" { XCTAssertNotEqual(headline, expected, line: line) }
                XCTAssertEqual(card.headline, expected.replacingOccurrences(of: "%@", with: "Bree"), line: line)
                XCTAssertEqual(card.detail, try detail.map { try XCTUnwrap(words[$0]) }, line: line)
                XCTAssertEqual(card.confirmation, try confirmation.map { try XCTUnwrap(words[$0]) }, line: line)
                XCTAssertEqual(card.button, button, line: line)
                XCTAssertEqual(card.banner, banner, line: line)
                if button == .check { XCTAssertEqual(card.command, .upgradeCheck, line: line) }
                if button == .cancel { XCTAssertEqual(card.command, .upgradeCancelID(intentID), line: line) }
                if button == nil || button == .lookAgain { XCTAssertNil(card.command, line: line) }
            }
            var value = try block()
            value.canUpdate = true
            value.assistant = .other
            try check(value, "Updates are installed from your default assistant.", nil, nil)
            value.assistant = .default
            let ready = "A new version of Briglia is ready."
            for kind in [UpdateBlock.Kind.managed, .none, .hostUnreported, .legacyHost] {
                value.app.kind = kind
                let message = kind == .managed ? "Updates Briglia and Briglia for Mac on your computer."
                    : kind == .none ? "Updates Briglia on your computer."
                    : "Updates Briglia on your computer. Briglia for Mac will need to be updated on the computer."
                try check(value, ready, .update, .offer, confirmation: message)
            }
            value.app.kind = .managed
            for security in [UpdateBlock.Security.critical, .fixes, .unknown, .none] {
                value.cli.latest?.security = security
                let offer = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", localize: t))
                let fixes = security == .critical || security == .fixes
                XCTAssertEqual(offer.headline, t(ready) + (fixes ? " " + t("It includes security fixes.") : ""))
                XCTAssertEqual(offer.versions, ["Briglia 0.2.84", language == "en" ? "Briglia for Mac 0.1.4" : "Briglia per Mac 0.1.4"])
            }
            value.canUpdate = false
            value.canCancel = true
            value.active = intent("pending_check")
            try check(value, "Checking for an update…", .cancel, .progress)
            value.active = intent("waiting")
            value.active?.waitingFor = .free
            try check(value, "The update will finish when %@ is free.", .cancel, .progress)
            // Several assistants, and it isn't known which one is working.
            XCTAssertEqual(UpdateCard.from(block: value, assistantName: nil, localize: t)?.headline,
                           language == "it" ? "L'aggiornamento si completerà quando tutti gli assistenti avranno finito il lavoro in corso."
                               : "The update will finish when every assistant is free.")
            // Downloaded, and waiting for the others: never for the one named here.
            value.active = intent("accepted")
            value.active?.waitingFor = .free
            try check(value, "The update will finish when every assistant is free.", .cancel, .progress)
            value.canCancel = false
            try check(value, "The update will finish when every assistant is free.", nil, .progress)
            value.canCancel = true
            value.active = intent("waiting")
            value.active?.waitingFor = .host
            try check(value, "Waiting for Briglia for Mac on the computer.", .cancel, .progress)
            for state in ["checking", "accepted", "future", "waiting"] {
                value.active = intent(state)
                try check(value, "Updating Briglia…", .cancel, .progress)
            }
            value.canCancel = false
            for state in ["deciding", "installing", "restart_pending"] {
                value.active = intent(state)
                try check(value, "Updating Briglia…", nil, .progress, detail: "Installing. This can't be cancelled now.")
            }
            for state in ["failed", "done", "cancelled", "revoked", "superseded"] {
                value.active = intent(state)
                value.active?.steps.append(.init(kind: .app, state: "pending_check", stepGen: 2))
                try check(value, "Checking for an update…", nil, .progress)
            }
            value.active = nil
            try check(value, "Briglia is up to date.", .check, nil)
            value.cli.check = .none
            try check(value, "No update check yet.", .check, nil)
            value.cli.check = .off
            try check(value, "Update checks are off.", .check, nil)
            value.app.check = .failed
            try check(value, "Couldn't check for updates.", .check, nil)
            value.app.kind = .none
            try check(value, "Update checks are off.", .check, nil)
            value.cli.check = .failed
            try check(value, "Couldn't check for updates.", .check, nil)
            value = try block()
            value.settled = intent("done", "done", outcome: "done")
            try check(value, "Briglia is up to date.", .check, nil)
            value.app.check = .none
            try check(value, "Briglia was updated.", nil, .outcome)
            value.settled = intent("failed", "host_gone", outcome: "partial")
            try check(value, "Briglia's engine was updated, but Briglia for Mac couldn't be.", nil, .attention)
            value.canUpdate = true
            try check(value, "Briglia's engine was updated, but Briglia for Mac couldn't be.", .tryAgain, .attention,
                      confirmation: "Updates Briglia and Briglia for Mac on your computer.")
            let failure = "Couldn't update Briglia. Your current version keeps working."
            value.settled = intent("failed", "not_started", outcome: "failed")
            try check(value, failure, .tryAgain, .attention, confirmation: "Updates Briglia and Briglia for Mac on your computer.")
            value.canUpdate = false
            for (outcome, line) in [
                ("cancelled", "The update was cancelled."), ("wiped", "The update was stopped because Briglia's data was erased."),
                ("revoked", "This phone's connection changed, so the update stopped.")
            ] {
                value.settled = intent(outcome, outcome, outcome: outcome)
                try check(value, line, nil, .outcome)
            }
            value.settled = intent("superseded", "superseded", outcome: "failed")
            try check(value, "Briglia's update changed. Look again.", .lookAgain, .attention)
            value.settled = intent("failed", "future", outcome: "future")
            try check(value, failure, .check, .attention)
            let details: [([String], String?)] = [
                (["offline", "older_feed"], "Your computer couldn't reach the update server."),
                (["no_build"], "There is no version for this computer yet."),
                (["unwritable"], "Briglia couldn't write its own files on the computer."),
                (["needs_newer_host"], "This version of the engine needs a newer Briglia for Mac."),
                (["trust_refused", "manifest_invalid"], "The update didn't pass Briglia's checks, so nothing was installed."),
                (["stuck_recovery", "unknown_outcome"], "Briglia couldn't confirm the result. Look at Briglia on the computer."),
                (["terminal_owner"], "Briglia is running in Terminal. Update it there with /upgrade."),
                (["host_gone"], "Briglia for Mac stopped answering, so it wasn't updated."),
                (["prerequisite_failed", "not_started", "future"], nil)
            ]
            for (codes, detail) in details {
                for code in codes {
                    value.settled = intent("failed", code, outcome: "failed")
                    try check(value, failure, .retryCheck, .attention, detail: detail)
                }
            }
        }
    }

    func testFailedUpdateWithoutOfferRetriesCheckInBothLanguages() throws {
        var value = try block()
        value.settled = intent("failed", "offline", outcome: "failed")
        for (language, expected) in [("en", "Try again"), ("it", "Riprova")] {
            let words = try table(language)
            func t(_ key: String) -> String { words[key] ?? "MISSING \(key)" }
            let card = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", localize: t))
            XCTAssertEqual(card.button, .retryCheck)
            XCTAssertEqual(card.button?.label(localize: t), expected)
            XCTAssertEqual(card.command, .upgradeCheck)
            XCTAssertNil(card.confirmation)
        }
    }

    func testUpToDateOffersPlainCheckInBothLanguages() throws {
        let value = try block()
        for (language, expected) in [("en", "Look for an update"), ("it", "Cerca un aggiornamento")] {
            let words = try table(language)
            func t(_ key: String) -> String { words[key] ?? "MISSING \(key)" }
            let card = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", localize: t))
            XCTAssertEqual(card.button, .check)
            XCTAssertEqual(card.button?.label(localize: t), expected)
            XCTAssertEqual(card.command, .upgradeCheck)
        }
    }

    func testOnlySuccessfulChecksAndNoOfferCanSayUpToDate() throws {
        var value = try block()
        let checks: [UpdateBlock.Check] = [.ok, .off, .failed, .none]
        for cli in checks {
            for app in checks {
                for offered in [true, false] {
                    value.cli.check = cli
                    value.app.check = app
                    value.canUpdate = offered
                    let card = UpdateCard.from(block: value, assistantName: "Bree")
                    XCTAssertEqual(card?.headline == "Briglia is up to date.", cli == .ok && app == .ok && !offered)
                }
            }
        }
        value = try block()
        value.app.offer = .init(version: "0.1.5")
        XCTAssertNotEqual(UpdateCard.from(block: value, assistantName: "Bree")?.headline, "Briglia is up to date.")
    }

    func testQuestionIsBoundToWhatOpenedItAndAdmissionIsSingleUse() throws {
        let target = AssistantTarget(assistant: "a", pairing: "b", chat: "c")
        var value = try block()
        value.canUpdate = true
        let first = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree"))
        let question = try XCTUnwrap(first.request(for: target, fromBanner: true))
        value.token = "1111222233334444"
        value.upgradeToken = intentID
        let refreshed = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree"))
        XCTAssertNotEqual(refreshed.command, question.command)
        XCTAssertEqual(question.command, .upgradeAll(token: token, admission: admission))
        XCTAssertEqual(question.target, target)
        var actions = UpdateActions()
        actions.record(question, tag: UUID())
        XCTAssertTrue(actions.alreadySent(question))
        XCTAssertFalse(actions.alreadySent(try XCTUnwrap(refreshed.request(for: target, fromBanner: false))))
        var remote = RemoteView()
        value.token = token
        value.upgradeToken = admission
        remote.status = .init(updates: value)
        XCTAssertTrue(try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: "c")).pending)
        remote.status?.updates?.upgradeToken = intentID
        remote.stateAskedAt = .distantPast
        XCTAssertTrue(try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: "c")).pending)
        remote.stateAskedAt = .distantFuture
        XCTAssertFalse(try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: "c")).pending)
        value.active = intent("waiting")
        value.canCancel = true
        let cancel = UpdateCard.from(block: value, assistantName: "Bree")?.request(for: target, fromBanner: false)
        value.active?.id = admission
        XCTAssertEqual(cancel?.command, .upgradeCancelID(intentID))
    }

    func testDismissalsAreScopedBoundedAndNeverHideActivity() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var actions = UpdateActions()
        var value = try block()
        value.canUpdate = true
        func card() throws -> UpdateCard {
            try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree",
                                          closed: UpdateActions().closed(in: "a", defaults: defaults)))
        }
        let offer = try card()
        actions.close(try XCTUnwrap(offer.closeKey), in: "a", defaults: defaults)
        value.upgradeToken = intentID
        XCTAssertNil(try card().banner)
        value.token = "0000111122223333"
        XCTAssertEqual(try card().banner, .offer)
        value.active = intent("checking")
        XCTAssertNil(try card().closeKey)
        XCTAssertEqual(try card().banner, .progress)
        value.canUpdate = false
        value.active = nil
        value.settled = intent("cancelled", "cancelled_user", outcome: "cancelled")
        XCTAssertEqual(try card().banner, .outcome)
        actions.close(try XCTUnwrap(card().closeKey), in: "a", defaults: defaults)
        XCTAssertNil(try card().banner)
        value.settled?.id = admission
        XCTAssertEqual(try card().banner, .outcome)
        let target = AssistantTarget(assistant: "bree", pairing: nil)
        let now = Date()
        let stale = RemoteView(status: .init(updates: value), asOf: now.addingTimeInterval(-7 * 86400))
        XCTAssertNil(actions.card(stale, target: target, name: "Bree", scope: suite, now: now)?.banner)
        for index in 0..<25 { actions.close(String(index), in: "a", defaults: defaults) }
        XCTAssertEqual(actions.closed(in: "a", defaults: defaults), (5..<25).map { String($0) })
        XCTAssertTrue(actions.closed(in: "b", defaults: defaults).isEmpty)
    }

    func testPressNotesAndBusyWording() throws {
        let busy = "Briglia is updating, try again in a moment."
        XCTAssertEqual(RemoteMapping.words(for: "busy", updating: true), busy)
        XCTAssertEqual(RemoteMapping.words(for: "busy"), "Your computer is busy with something that cannot be interrupted. Try again in a moment.")
        var value = try block()
        func reply(_ code: String, success: Bool = false, banner: Bool = true, command: PhoneCommand = .upgradeCheck) throws -> UpdateCard {
            let phase = RemoteDesk.Phase.done(ok: success, code: code, lines: ["ignored"])
            let active = value.active != nil
            let press = RemoteView.Press(id: UUID(), ask: .command(command), at: Date(),
                                         outcome: RemoteMapping.outcome(phase, updating: active), updating: active)
            return try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", lastResult: press, fromBanner: banner))
        }
        XCTAssertNil(try reply("done", success: true).note)
        XCTAssertEqual(try reply("partial", success: true).headline, "Briglia's engine was updated, but Briglia for Mac couldn't be.")
        XCTAssertEqual(try reply("uncertain", success: true).note, "Your computer saved the request but couldn't confirm it yet. Look again in a moment.")
        XCTAssertEqual(try reply("not_included", success: true).note, "An update was already running. Briglia for Mac will be offered again after it.")
        XCTAssertEqual(try reply("unknown").bannerNote, "Your computer no longer knows this update.")
        XCTAssertEqual(try reply("request_unreadable").note, "Your computer couldn't read its update records. Look at Briglia on the computer.")
        XCTAssertEqual(try reply("revoked").note, RemoteMapping.words(for: "revoked"))
        XCTAssertEqual(try reply("busy").note, RemoteMapping.words(for: "busy"))
        XCTAssertNil(try reply("unknown", banner: false).banner)
        XCTAssertEqual(try reply("unknown").banner, .attention)
        for code in ["stale_generation", "invalid_token", "superseded"] {
            XCTAssertEqual(try reply(code).headline, "Briglia's update changed. Look again.")
            XCTAssertEqual(try reply(code).button, .lookAgain)
            XCTAssertNil(try reply(code).command)
        }
        value.active = intent("waiting")
        value.canCancel = true
        let cancel = try reply("busy", command: .upgradeCancelID(intentID))
        XCTAssertEqual(cancel.note, busy)
        XCTAssertEqual(cancel.button, .tryAgain)
        XCTAssertEqual(cancel.command, .upgradeCancelID(intentID))
        XCTAssertEqual(try reply("busy").command, .upgradeCancelID(intentID))
        let retry = try reply("busy", command: .upgradeAll(token: token, admission: admission))
        XCTAssertEqual(retry.button, .tryAgain)
        XCTAssertNil(retry.command, "an old admission must never be resent")
    }

    func testBusyAcrossCommandsRoutesAndProvidersKeepsTheStateAtTheAnswer() throws {
        var value = try block()
        value.active = intent("installing")
        var report = RemoteDesk.Report()
        report.state = RemoteState(id: "read", version: 1, status: .init(updates: value))
        let requests: [RemoteDesk.Ask] = [
            .command(.archiveInline(true)), .command(.restart),
            .route(.init(change: .effort("high"), expect: .init())),
            .provider(.init(kind: .serverCheck(address: "https://example.test")))
        ]
        for (index, ask) in requests.enumerated() {
            report.records.append(.init(id: String(index), tag: UUID(), ask: ask, at: 1,
                                        phase: .done(ok: false, code: "busy", lines: []), updating: true))
        }
        report.state?.status?.updates?.active = nil
        for press in RemoteMapping.view(report).presses {
            XCTAssertEqual(press.outcome, .refused(code: "busy", text: "Briglia is updating, try again in a moment.", lines: []))
        }
    }

    func testRetryOutcomesAreIndependentOfOfferAndPreviousIntentDismissals() throws {
        var value = try block()
        value.canUpdate = true
        let closedOffer = "offer." + token
        for outcome in ["failed", "partial"] {
            value.settled = intent("failed", "offline", outcome: outcome)
            let first = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", closed: [closedOffer]))
            XCTAssertEqual(first.banner, .attention)
            XCTAssertEqual(first.button, .tryAgain)
            XCTAssertEqual(first.closeKey, "settled." + intentID)
            let closed = [closedOffer, try XCTUnwrap(first.closeKey)]
            XCTAssertNil(UpdateCard.from(block: value, assistantName: "Bree", closed: closed)?.banner)
            value.settled?.id = admission
            let next = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", closed: closed))
            XCTAssertEqual(next.banner, .attention)
            XCTAssertEqual(next.closeKey, "settled." + admission)
            XCTAssertEqual(next.command, .upgradeAll(token: token, admission: admission))
        }
    }

    func testAllReportedChecksForEveryKindAndSettledDone() throws {
        let checks: [UpdateBlock.Check] = [.ok, .off, .failed, .none]
        var value = try block()
        for kind in [UpdateBlock.Kind.managed, .hostUnreported, .legacyHost, .none] {
            value.app.kind = kind
            for cli in checks {
                for app in checks {
                    value.cli.check = cli
                    value.app.check = app
                    for done in [false, true] {
                        value.settled = done ? intent("done", "done", outcome: "done") : nil
                        for offer in [false, true] {
                            value.canUpdate = offer
                            let card = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree"))
                            let context = "\(kind) cli=\(cli) app=\(app) done=\(done) offer=\(offer)"
                            let current = cli == .ok && app == .ok && !offer
                            XCTAssertEqual(card.headline == "Briglia is up to date.", current, context)
                            let failed = cli == .failed || (kind == .managed && app == .failed)
                            XCTAssertEqual(card.headline == "Couldn't check for updates.", failed && !done && !offer, context)
                            if done && !current && !offer {
                                XCTAssertEqual(card.headline, "Briglia was updated.", context)
                                XCTAssertEqual(card.banner, .outcome, context)
                                XCTAssertNil(card.button, context)
                                XCTAssertNil(card.command, context)
                            }
                        }
                    }
                }
            }
        }
    }

    func testSupersededLookAgainClosesTheSameSettlementWithOrWithoutAnOffer() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for offer in [true, false] {
            var value = try block()
            value.settled = intent("superseded", "superseded", outcome: "failed")
            value.canUpdate = offer
            let scope = String(offer)
            let remote = RemoteView(status: .init(updates: value))
            var actions = UpdateActions()
            let target = AssistantTarget(assistant: "bree", pairing: nil)
            let card = try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: scope, defaults: defaults))
            XCTAssertEqual(card.headline, "Briglia's update changed. Look again.")
            XCTAssertEqual(card.button, .lookAgain)
            XCTAssertEqual(card.banner, .attention)
            XCTAssertEqual(card.closeKey, "settled." + intentID)
            XCTAssertNil(card.command)
            actions.lookAgain(remote, scope: scope, defaults: defaults)
            let again = try XCTUnwrap(UpdateActions().card(remote, target: target, name: "Bree", scope: scope, defaults: defaults))
            XCTAssertEqual(again.button, offer ? .update : .check)
            XCTAssertEqual(again.banner, offer ? .offer : nil)
            XCTAssertEqual(again.command, offer ? .upgradeAll(token: token, admission: admission) : .upgradeCheck)
        }
    }

    func testBusyCannotTakeOverAnOfferOrAnActiveIntent() throws {
        var value = try block()
        let install = PhoneCommand.upgradeAll(token: token, admission: admission)
        func busy(_ command: PhoneCommand) -> RemoteView.Press {
            .init(id: UUID(), ask: .command(command), at: Date(),
                  outcome: .refused(code: "busy", text: "busy", lines: []), updating: true)
        }
        let check = busy(.upgradeCheck)
        let cancel = busy(.upgradeCancelID(intentID))
        let update = busy(install)
        func card(_ press: RemoteView.Press) throws -> UpdateCard {
            try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree", lastResult: press, fromBanner: true))
        }
        XCTAssertEqual(try card(check).command, .upgradeCheck)
        value.canUpdate = true
        value.upgradeToken = intentID
        let retry = try card(update)
        XCTAssertEqual(retry.button, .tryAgain)
        XCTAssertNotNil(retry.confirmation)
        XCTAssertEqual(retry.command, .upgradeAll(token: token, admission: intentID))
        value.token = "1111222233334444"
        for press in [check, cancel, update] {
            let newer = try card(press)
            XCTAssertEqual(newer.button, .update)
            XCTAssertEqual(newer.command, .upgradeAll(token: "1111222233334444", admission: intentID))
            XCTAssertEqual(newer.banner, .offer)
            XCTAssertNil(newer.note)
            XCTAssertNil(newer.bannerNote)
        }
        value.active = intent("waiting")
        value.canCancel = true
        value.canUpdate = false
        XCTAssertEqual(try card(cancel).button, .tryAgain)
        value.active?.id = admission
        for press in [check, cancel, update] {
            let newer = try card(press)
            XCTAssertEqual(newer.command, .upgradeCancelID(admission))
            XCTAssertEqual(newer.button, .cancel)
            XCTAssertEqual(newer.banner, .progress)
            XCTAssertNil(newer.note)
        }
        value.active = intent("installing")
        value.canCancel = false
        XCTAssertNil(try card(cancel).note)
        XCTAssertNil(try card(cancel).button)
    }

    func testBusyFinishAndCancelKeepWaitingUntilTheComputerClearsTheAttempt() {
        for action in ["finish", "cancel"] {
            var view = RemoteView()
            view.asOf = .distantPast
            view.signIn = .init(attempt: "A", state: "waiting", mode: "paste", expiresAt: nil, url: nil)
            let ask = ProviderAsk(kind: .signIn(action: action, attempt: "A", login: nil))
            view.presses = [.init(id: UUID(), ask: .provider(ask), at: Date(),
                                  outcome: .refused(code: "busy", text: "", lines: []))]
            XCTAssertEqual(SignInPhase.of(view), .waiting(attempt: "A", url: nil))
            view.signIn = nil
            view.stateAskedAt = .distantFuture
            XCTAssertEqual(SignInPhase.of(view), .idle)
        }
    }

    func testExternalOriginsUseTheSameActiveAndSettledCards() throws {
        for (origin, state, code) in [("terminal", "done", "done"), ("telegram", "failed", "offline")] {
            let record = """
            {"id":"\(intentID)","origin":"\(origin)","waiting_for":null,"outcome":"\(state)",
             "steps":[{"kind":"cli","state":"\(state)","outcome":"\(code)","step_gen":1}]}
            """
            let wire = json.replacingOccurrences(of: "\"active\":null", with: "\"active\":null,\"settled\":" + record)
            var value = try XCTUnwrap(status(wire).updates)
            value.app.check = .none
            let card = try XCTUnwrap(UpdateCard.from(block: value, assistantName: "Bree"))
            XCTAssertEqual(card.closeKey, "settled." + intentID)
            XCTAssertEqual(card.banner, origin == "terminal" ? .outcome : .attention)
            XCTAssertEqual(card.headline, origin == "terminal" ? "Briglia was updated." :
                           "Couldn't update Briglia. Your current version keeps working.")
            let running = """
            {"id":"\(intentID)","origin":"\(origin)","waiting_for":"free","outcome":null,
             "steps":[{"kind":"cli","state":"waiting","outcome":null,"step_gen":1}]}
            """
            let active = try status(json.replacingOccurrences(of: "\"active\":null", with: "\"active\":" + running))
            XCTAssertEqual(UpdateCard.from(block: active.updates, assistantName: "Bree")?.headline, "The update will finish when Bree is free.")
        }
    }

    func testVersionNoticePersistsByScopeAndClosesByVersion() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var actions = UpdateActions()
        var value = try block()
        let target = AssistantTarget(assistant: "bree", pairing: "phone")
        func read(_ version: String, _ scope: String = "chat") throws -> UpdateCard {
            value.cli.version = version
            let remote = RemoteView(status: .init(updates: value))
            actions.observe(remote, scope: scope, defaults: defaults)
            return try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: scope, defaults: defaults))
        }
        XCTAssertNil(try read("0.2.99").banner)
        XCTAssertNil(try read("0.2.99").banner)
        actions = UpdateActions()
        let higher = try read("0.2.100")
        XCTAssertEqual(higher.headline, "Briglia was updated to 0.2.100.")
        XCTAssertEqual(higher.banner, .outcome)
        XCTAssertEqual(higher.closeKey, "version.0.2.100")
        XCTAssertNil(higher.command)
        XCTAssertNil(higher.button)
        for language in ["en", "it"] {
            let words = try table(language)
            let card = UpdateCard.from(block: value, assistantName: "Bree", versionNotice: true, localize: { words[$0] ?? "" })
            XCTAssertEqual(card?.headline, language == "en" ? higher.headline : "Briglia è stato aggiornato alla versione 0.2.100.")
        }
        XCTAssertNil(try read("0.2.101", "new pairing").banner)
        XCTAssertNil(try read("0.2.101", "after wipe").banner)
        actions = UpdateActions()
        XCTAssertEqual(try read("0.2.100").headline, higher.headline)
        actions.close(try XCTUnwrap(higher.closeKey), in: "chat", defaults: defaults)
        actions = UpdateActions()
        XCTAssertNil(try read("0.2.100").banner)
        XCTAssertNil(try read("0.2.83").banner)
        XCTAssertNil(try read("0.2.100").banner)
        XCTAssertEqual(try read("0.2.101").headline, "Briglia was updated to 0.2.101.")
        XCTAssertNil(try read("0.2.beta").banner)
        XCTAssertNil(try read("0.2.102").banner)
        XCTAssertNil(try read("0..103").banner)
        XCTAssertNil(try read("0.2.103").banner)
        value.assistant = .other
        XCTAssertNil(try read("0.2.104").banner)
        value.assistant = .default
        for i in 0..<20 { XCTAssertNil(try read("0.2.83", "scope-\(i)").banner) }
        XCTAssertNil(try read("0.2.105").banner, "an evicted chat starts with a new baseline")
    }

    func testOnlyNewCLISuccessCoversAVersionChange() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var actions = UpdateActions()
        var value = try block()
        value.app.check = .none
        let target = AssistantTarget(assistant: "bree", pairing: "phone")
        func read(_ version: String) throws -> UpdateCard {
            value.cli.version = version
            let remote = RemoteView(status: .init(updates: value))
            actions.observe(remote, scope: suite, defaults: defaults)
            return try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: suite, defaults: defaults))
        }
        XCTAssertNil(try read("0.2.83").banner)
        value.settled = intent("done", "done", outcome: "done")
        let covered = try read("0.2.84")
        XCTAssertEqual(covered.headline, "Briglia was updated.")
        XCTAssertEqual(covered.closeKey, "settled." + intentID)
        XCTAssertEqual(covered.banner, .outcome)
        actions = UpdateActions()
        XCTAssertEqual(try read("0.2.85").headline, "Briglia was updated to 0.2.85.", "old success still projected")
        value.settled?.id = admission
        XCTAssertEqual(try read("0.2.85").closeKey, "settled." + admission, "late covering record")
        value.settled = nil
        XCTAssertNil(try read("0.2.85").banner)
        value.settled = intent("done", "done", outcome: "done")
        value.settled?.steps[0].kind = .app
        XCTAssertEqual(try read("0.2.86").headline, "Briglia was updated to 0.2.86.")
        value.settled = intent("failed", "offline", outcome: "failed")
        value.settled?.id = "22222222222222222222222222222222"
        XCTAssertEqual(try read("0.2.86").banner, .attention, "a later failure replaces the notice")
        value.settled = nil
        value.active = intent("restart_pending")
        XCTAssertEqual(try read("0.2.87").banner, .progress)
        value.active = nil
        XCTAssertNil(try read("0.2.87").banner)
    }

    func testClosedVersionCoversOnlyItsLateSuccessfulSettlement() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var actions = UpdateActions()
        var value = try block()
        value.app.check = .none
        let target = AssistantTarget(assistant: "bree", pairing: "phone")
        func read() throws -> UpdateCard {
            let remote = RemoteView(status: .init(updates: value))
            actions.observe(remote, scope: suite, defaults: defaults)
            return try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: suite, defaults: defaults))
        }
        XCTAssertNil(try read().banner)
        value.cli.version = "0.2.85"
        let notice = try read()
        XCTAssertEqual(notice.banner, .outcome)
        XCTAssertEqual(notice.closeKey, "version.0.2.85")
        actions.close(try XCTUnwrap(notice.closeKey), in: suite, defaults: defaults)
        actions = UpdateActions()
        value.settled = intent("done", "done", outcome: "done")
        XCTAssertNil(try read().banner)
        actions = UpdateActions()
        XCTAssertNil(try read().banner)
        value.settled = intent("failed", "offline", outcome: "failed")
        value.settled?.id = admission
        let failure = try read()
        XCTAssertEqual(failure.banner, .attention)
        XCTAssertEqual(failure.closeKey, "settled." + admission)
        value.cli.version = "0.2.86"
        XCTAssertEqual(try read().closeKey, "version.0.2.86")
        XCTAssertEqual(try read().banner, .outcome)
    }

    func testBusyNoteStaysRetiredAfterAnInterveningIntent() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var actions = UpdateActions()
        var value = try block()
        let target = AssistantTarget(assistant: "bree", pairing: "phone")
        var press = RemoteView.Press(id: UUID(), ask: .command(.upgradeCheck), at: Date(),
                                     outcome: .refused(code: "busy", text: "busy", lines: []))
        func read() throws -> UpdateCard {
            let remote = RemoteView(status: .init(updates: value), presses: [press])
            actions.observe(remote, scope: suite, defaults: defaults)
            return try XCTUnwrap(actions.card(remote, target: target, name: "Bree", scope: suite, defaults: defaults))
        }
        XCTAssertEqual(try read().note, "busy")
        value.active = intent("waiting")
        value.canCancel = true
        XCTAssertEqual(try read().command, .upgradeCancelID(intentID))
        XCTAssertNil(try read().note)
        value.active = nil
        value.canCancel = false
        XCTAssertNil(try read().note)
        // Even a computer that repeats its token pair cannot make an
        // install refusal displace the new intent's Cancel.
        value.canUpdate = true
        press = .init(id: UUID(), ask: .command(.upgradeAll(token: token, admission: admission)), at: Date(),
                      outcome: .refused(code: "busy", text: "busy", lines: []), updating: true)
        XCTAssertEqual(try read().button, .tryAgain)
        XCTAssertNil(try read().command)
        value.canUpdate = false
        value.active = intent("waiting")
        value.canCancel = true
        XCTAssertEqual(try read().button, .cancel)
        XCTAssertEqual(try read().command, .upgradeCancelID(intentID))
        XCTAssertNil(try read().note)
    }
}
