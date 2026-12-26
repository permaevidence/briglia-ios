import Foundation

/// One projection for both surfaces. A nil card selects the original
/// updateLine controls, including their original confirmation.
struct UpdateCard: Equatable {
    enum Style { case offer, progress, outcome, attention }
    enum Button {
        case update, cancel, tryAgain, lookAgain, check, retryCheck

        var isCheck: Bool { self == .check || self == .retryCheck }

        func label(localize t: (String) -> String = L) -> String {
            switch self {
            case .update: return t("Update Briglia")
            case .cancel: return t("Cancel")
            case .tryAgain, .retryCheck: return t("Try again")
            case .lookAgain: return t("Look again")
            case .check: return t("Look for an update")
            }
        }
    }

    var versions: [String]
    var headline: String
    var detail: String?
    var button: Button?
    var command: PhoneCommand?
    var confirmation: String?
    var banner: Style?
    var closeKey: String?
    var note: String?
    var bannerNote: String?
    // A refusal can be the sole reason for the row. In that case the
    // status-only check line must not become the banner's headline.
    var refusalOnly = false
    var bannerHeadline: String { refusalOnly ? (bannerNote ?? headline) : headline }
    var pending = false
    /// The displayed snapshot can outlive a change of selection.
    var owner: AssistantTarget?

    struct Request: Equatable {
        let target: AssistantTarget
        let command: PhoneCommand
        let message: String?
        let fromBanner: Bool
    }

    /// Take the whole question from the displayed value, once. Even a
    /// routine status poll issues a different admission token.
    func request(for target: AssistantTarget?, fromBanner: Bool) -> Request? {
        guard let target, owner == nil || owner == target, let command, command.line != nil, !pending else { return nil }
        return Request(target: target, command: command, message: confirmation, fromBanner: fromBanner)
    }

    /// `assistantName`: the assistant an update waits for. Nil: it waits for
    /// several, or it isn't known which one is working.
    static func from(block: UpdateBlock?, assistantName: String?, lastResult: RemoteView.Press? = nil,
                     fromBanner: Bool = false, closed: [String] = [], versionNotice: Bool = false,
                     localize t: (String) -> String = L) -> Self? {
        guard let block else { return nil }
        var versions = [String(format: t("Briglia %@"), block.cli.version)]
        if let version = block.app.version { versions.append(String(format: t("Briglia for Mac %@"), version)) }
        var card = Self(versions: versions, headline: "")
        guard block.assistant == .default else {
            card.headline = t("Updates are installed from your default assistant.")
            return card
        }

        let current = block.cli.check == .ok && block.app.check == .ok && !block.canUpdate && block.app.offer == nil
        let failedCheck = block.cli.check == .failed || (block.app.kind == .managed && block.app.check == .failed)
        // Once acknowledged, an unchanged supersession must yield to the
        // new selection (or the ordinary check controls) on both surfaces.
        let settled = block.settled.flatMap { intent in
            intent.superseded && closed.contains(intent.closeKey) ? nil : intent
        }
        let outcomeKey = settled?.closeKey ?? lastResult.map { "reply." + $0.id.uuidString }
        // Some replies can name a final outcome directly. The ordinary
        // "done" reply means admission only and cannot prove completion.
        var outcome = settled?.outcome
        if block.active == nil, settled == nil, let press = lastResult,
           case .command(let command) = press.ask, command.unifiedUpgrade,
           case .done(let code, _) = press.outcome, ["partial", "failed", "cancelled", "revoked", "wiped"].contains(code) {
            outcome = code
        }
        let updating = t("Updating Briglia…")
        let upToDate = t("Briglia is up to date.")
        let changed = t("Briglia's update changed. Look again.")
        let failure = t("Couldn't update Briglia. Your current version keeps working.")
        let partial = t("Briglia's engine was updated, but Briglia for Mac couldn't be.")
        let failedStep = settled?.steps.first { $0.state == "failed" }
        let reason = outcome == "failed" ? failureDetail(for: failedStep?.outcome).map(t) : nil
        if let active = block.active {
            card.banner = .progress
            let state = active.steps.first { !$0.terminal }?.state
            let installing = ["deciding", "installing", "restart_pending"].contains(state ?? "")
            if state == "pending_check" {
                card.headline = t("Checking for an update…")
            } else if state == "waiting", active.waitingFor == .free {
                card.headline = assistantName.map { String(format: t("The update will finish when %@ is free."), $0) }
                    ?? t("The update will finish when every assistant is free.")
            } else if state == "accepted", active.waitingFor == .free {
                // Downloaded. It waits for the others now, whoever they are.
                card.headline = t("The update will finish when every assistant is free.")
            } else if active.waitingFor == .host {
                card.headline = t("Waiting for Briglia for Mac on the computer.")
            } else {
                card.headline = updating
                if installing { card.detail = t("Installing. This can't be cancelled now.") }
            }
            if block.canCancel && !installing {
                card.button = .cancel
                card.command = .upgradeCancelID(active.id)
            }
        } else if settled?.superseded == true {
            card.headline = changed
            card.button = .lookAgain
            card.banner = .attention
            card.closeKey = outcomeKey
        } else if block.canUpdate, let token = block.token, let admission = block.upgradeToken {
            card.headline = t("A new version of Briglia is ready.")
            if block.cli.latest?.security == .critical || block.cli.latest?.security == .fixes {
                card.headline += " " + t("It includes security fixes.")
            }
            card.banner = .offer
            card.closeKey = "offer." + token
            card.button = .update
            // Retry uses the displayed pair, dismissal belongs to the result.
            if outcome == "partial" || outcome == "failed" {
                card.closeKey = outcomeKey
                card.headline = outcome == "partial" ? partial : failure
                card.detail = reason
                card.button = .tryAgain
                card.banner = .attention
            }
            card.command = .upgradeAll(token: token, admission: admission)
            switch block.app.kind {
            case .managed: card.confirmation = t("Updates Briglia and Briglia for Mac on your computer.")
            case .none: card.confirmation = t("Updates Briglia on your computer.")
            case .legacyHost, .hostUnreported:
                card.confirmation = t("Updates Briglia on your computer. Briglia for Mac will need to be updated on the computer.")
            }
        } else if (settled != nil || outcome != nil) && outcome != "up_to_date" {
            // The wire has no settlement time. The CLI projects only its
            // newest intent, and drops it seven days after settlement.
            card.closeKey = outcomeKey
            card.banner = .outcome
            switch outcome {
            case "done":
                card.headline = current ? upToDate : t("Briglia was updated.")
                if current { card.banner = nil; card.button = .check }
            case "partial":
                card.headline = partial
                card.banner = .attention
            case "cancelled": card.headline = t("The update was cancelled.")
            case "revoked": card.headline = t("This phone's connection changed, so the update stopped.")
            case "wiped": card.headline = t("The update was stopped because Briglia's data was erased.")
            default:
                card.headline = failure
                card.banner = .attention
                card.button = outcome == "failed" ? .retryCheck : .check
                card.detail = reason
            }
        } else {
            card.button = .check
            if failedCheck {
                card.headline = t("Couldn't check for updates.")
            } else if block.cli.check == .off || (block.cli.check == .ok && block.app.check == .off) {
                card.headline = t("Update checks are off.")
            } else if current { card.headline = upToDate }
            else { card.headline = t("No update check yet.") }
        }
        let versionKey = "version." + block.cli.version
        if versionNotice, block.active == nil, settled?.superseded != true, !closed.contains(versionKey) {
            // A further offer stays actionable while the notice is visible.
            card.detail = block.canUpdate ? card.headline : nil
            if !block.canUpdate { card.button = nil }
            card.headline = String(format: t("Briglia was updated to %@."), block.cli.version)
            card.banner = .outcome
            card.closeKey = versionKey
        }
        if card.button?.isCheck == true { card.command = .upgradeCheck }

        if let press = lastResult, case .command(let sent) = press.ask, sent.unifiedUpgrade {
            var refused = false
            switch press.outcome {
            case .done("done", _): break
            case .done("not_included", _):
                card.note = t("An update was already running. Briglia for Mac will be offered again after it.")
            case .done("uncertain", _):
                card.note = t("Your computer saved the request but couldn't confirm it yet. Look again in a moment.")
            case .refused(let code, let text, _):
                refused = true
                switch code {
                case "superseded", "invalid_token", "stale_generation":
                    if block.active == nil {
                        card.headline = changed
                        card.detail = nil
                        card.button = .lookAgain
                        card.command = nil
                        card.confirmation = nil
                    } else { card.note = changed }
                case "unknown": card.note = t("Your computer no longer knows this update.")
                case "request_unreadable":
                    card.note = t("Your computer couldn't read its update records. Look at Briglia on the computer.")
                case "revoked": card.note = text
                case "busy":
                    // A check or cancellation can retry only its own action.
                    // Installation requires the same selection, a fresh
                    // admission and another confirmation.
                    if case .upgradeAll(let token, let admission) = sent, token == block.token,
                       admission == block.upgradeToken, card.command == sent || (press.updating && block.active != nil) {
                        // Still looking at the issued pair. Only a read
                        // is possible until a replacement arrives.
                        card.button = .tryAgain
                        card.command = nil
                        card.confirmation = nil
                    } else if !card.canRetry(sent) {
                        refused = false
                        break
                    } else if press.updating { card.button = .tryAgain }
                    card.note = text
                default: card.note = failure
                }
            case .waiting, .unsure:
                card.note = t("Waiting for your computer…")
                card.pending = card.command == sent || (sent.admissionID != nil && card.command?.admissionID != nil)
            case .notSent: card.note = t("This could not be sent. Try again in a moment.")
            case .noAnswer, .expired, .notKnown: card.note = t("Your computer did not answer. Try again.")
            case .done(let code, _): if code != outcome { card.note = failure }
            }
            if fromBanner {
                card.bannerNote = card.note
                if refused {
                    card.refusalOnly = card.banner == nil
                    card.banner = .attention
                    if block.active == nil, card.closeKey == nil { card.closeKey = "reply." + press.id.uuidString }
                }
            }
        }
        if let key = card.closeKey, closed.contains(key) { card.banner = nil }
        return card
    }

    func canRetry(_ sent: PhoneCommand) -> Bool {
        if case .upgradeAll(let old, _) = sent, case .upgradeAll(let new, _) = command { return old == new }
        return command == sent
    }

    private static func failureDetail(for code: String?) -> String? {
        switch code {
        case "offline", "older_feed": return "Your computer couldn't reach the update server."
        case "no_build": return "There is no version for this computer yet."
        case "unwritable": return "Briglia couldn't write its own files on the computer."
        case "needs_newer_host": return "This version of the engine needs a newer Briglia for Mac."
        case "trust_refused", "manifest_invalid": return "The update didn't pass Briglia's checks, so nothing was installed."
        case "stuck_recovery", "unknown_outcome": return "Briglia couldn't confirm the result. Look at Briglia on the computer."
        case "terminal_owner": return "Briglia is running in Terminal. Update it there with /upgrade."
        case "host_gone": return "Briglia for Mac stopped answering, so it wasn't updated."
        default: return nil
        }
    }
}

private extension UpdateBlock.Intent {
    var closeKey: String { "settled." + id }
    var superseded: Bool { steps.contains { $0.outcome == "superseded" || $0.state == "superseded" } }
    var installedCLI: Bool { steps.contains { $0.kind == .cli && $0.state == "done" } }
}

/// One baseline per chat. An older success can remain in the block for
/// seven days, so its mere presence doesn't explain another version change.
private struct VersionReading: Codable, Equatable {
    let scope: String
    let version: String
    let settledID: String?
    var noticeAt: Date?

    init(_ block: UpdateBlock, scope: String, previous: VersionReading?, now: Date) {
        self.scope = scope
        version = block.cli.version
        settledID = block.settled?.id ?? previous?.settledID
        guard let previous else { return }
        let newSettlement = settledID != previous.settledID
        if version == previous.version {
            // A later result takes over the row, including a CLI success
            // projected one reading after the new version.
            if !newSettlement, block.active == nil { noticeAt = previous.noticeAt }
        } else if Self.higher(version, than: previous.version), block.active == nil,
                  !(newSettlement && block.settled?.installedCLI == true) {
            noticeAt = now
        }
    }

    private static func higher(_ version: String, than previous: String) -> Bool {
        func components(_ value: String) -> [Substring]? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            return parts.map { $0.drop(while: { $0 == "0" }) }
        }
        guard let old = components(previous), let new = components(version) else { return false }
        for i in 0..<max(old.count, new.count) {
            let a = i < old.count ? old[i] : ""
            let b = i < new.count ? new[i] : ""
            if a.count != b.count { return a.count < b.count }
            if a != b { return a < b }
        }
        return false
    }
}

/// Only version readings and dismissals survive relaunch.
struct UpdateActions {
    private typealias Submission = (target: AssistantTarget, token: String, admission: String, at: Date)
    private var submissions: [String: Submission] = [:]
    private var bannerPresses: [String: (target: AssistantTarget, tag: UUID)] = [:]
    private var acknowledgements: [String: UUID] = [:]

    mutating func retain(_ targets: [AssistantTarget]) {
        submissions = submissions.filter { targets.contains($0.value.target) }
        bannerPresses = bannerPresses.filter { targets.contains($0.value.target) }
        let places = Set(targets.compactMap(\.place))
        acknowledgements = acknowledgements.filter { places.contains($0.key) }
    }
    private var closedByScope: [String: [String]] = [:]
    private var readings: [VersionReading]?
    private static let versionsKey = "briglia.updateVersions"

    /// Called on link changes, never as a side effect of drawing either view.
    mutating func observe(_ remote: RemoteView, scope: String, defaults: UserDefaults = .standard,
                          now: Date = Date(), owner: AssistantTarget? = nil) {
        guard let block = remote.status?.updates, block.assistant == .default else { return }
        if readings == nil {
            readings = defaults.data(forKey: Self.versionsKey).flatMap {
                try? JSONDecoder().decode([VersionReading].self, from: $0)
            } ?? []
        }
        let old = readings?.first { $0.scope == scope }
        let next = VersionReading(block, scope: scope, previous: old, now: now)
        // A late success can give an already dismissed version change its
        // intent ID. Carry the dismissal to that one result, once.
        if let old, old.noticeAt != nil, old.version == next.version,
           let intent = block.settled, intent.id != old.settledID,
           intent.installedCLI, intent.outcome == "done",
           closed(in: scope, defaults: defaults).contains("version." + old.version) {
            close(intent.closeKey, in: scope, defaults: defaults)
        }
        // Retire a moot refusal permanently, even if a later document
        // happens to offer the same operation again.
        let place = owner?.place ?? scope
        if let press = remote.updatePress, press.id != acknowledgements[place], case .refused("busy", _, _) = press.outcome,
           case .command(let sent) = press.ask {
            let current = UpdateCard.from(block: block, assistantName: "", closed: closed(in: scope, defaults: defaults),
                                          versionNotice: next.noticeAt != nil)
            if current?.canRetry(sent) != true { acknowledgements[place] = press.id }
        }
        // With several live chats the last element changes on each pass.
        guard next != old else { return }
        var recent = readings?.filter { $0.scope != scope } ?? []
        recent.append(next)
        readings = Array(recent.suffix(20))
        if let data = try? JSONEncoder().encode(readings) { defaults.set(data, forKey: Self.versionsKey) }
    }

    private func key(_ scope: String) -> String { "briglia.closedUpdates." + scope }

    func closed(in scope: String, defaults: UserDefaults = .standard) -> [String] {
        closedByScope[scope] ?? defaults.stringArray(forKey: key(scope)) ?? []
    }

    mutating func close(_ value: String, in scope: String, defaults: UserDefaults = .standard) {
        let recent = closed(in: scope, defaults: defaults).filter { $0 != value } + [value]
        let kept = Array(recent.suffix(20))
        closedByScope[scope] = kept
        defaults.set(kept, forKey: key(scope))
    }

    func alreadySent(_ request: UpdateCard.Request) -> Bool {
        guard let sent = submissions[request.target.assistant] else { return false }
        return sent.target == request.target && sent.admission == request.command.admissionID
    }

    mutating func record(_ request: UpdateCard.Request, tag: UUID) {
        if case .upgradeAll(let token, let admission) = request.command {
            submissions[request.target.assistant] = (request.target, token, admission, Date())
        }
        bannerPresses[request.target.assistant] = request.fromBanner ? (request.target, tag) : nil
    }

    mutating func lookAgain(_ remote: RemoteView, scope: String, defaults: UserDefaults = .standard,
                            owner: AssistantTarget? = nil) {
        acknowledgements[owner?.place ?? scope] = remote.updatePress?.id
        if let intent = remote.status?.updates?.settled, intent.superseded {
            close(intent.closeKey, in: scope, defaults: defaults)
        }
    }

    func card(_ remote: RemoteView, target: AssistantTarget, name: String?, scope: String, now: Date = Date(),
              defaults: UserDefaults = .standard) -> UpdateCard? {
        guard var block = remote.status?.updates else { return nil }
        // The CLI applies the seven-day cutoff at origin. Also bound old
        // cached readings if a disconnected phone hasn't heard from it.
        let cutoff = now.addingTimeInterval(-7 * 86400)
        if let read = remote.asOf, read <= cutoff { block.settled = nil }
        let acknowledged = acknowledgements[target.place ?? scope]
        let banner = bannerPresses[target.assistant]
        let bannerPress = banner?.target == target ? banner?.tag : nil
        let press = remote.updatePress.flatMap { $0.id == acknowledged || $0.at <= cutoff ? nil : $0 }
        let notice = readings?.first { $0.scope == scope && $0.version == block.cli.version }?.noticeAt
        guard var card = UpdateCard.from(block: block, assistantName: name, lastResult: press,
                                         fromBanner: press?.id == bannerPress, closed: closed(in: scope, defaults: defaults),
                                         versionNotice: notice.map { $0 > cutoff } ?? false) else { return nil }
        card.owner = target
        if let sent = submissions[target.assistant], sent.target == target,
           case .upgradeAll(let token, let admission) = card.command {
            // The button may already have a new admission from a poll that
            // landed while the alert was open. A different id for the
            // same selection is usable only after a post-tap read.
            let refreshed = remote.stateAskedAt.map { $0 > sent.at } ?? false
            if admission == sent.admission || (token == sent.token && !refreshed) {
                card.pending = true
            }
        }
        return card
    }
}

extension RemoteView {
    var updatePress: Press? {
        latest { ask in
            if case .command(let command) = ask { return command.unifiedUpgrade }
            return false
        }
    }
}

extension AppStore {

    var updateCard: UpdateCard? {
        guard let remote, let target else { return nil }
        let computer = assistantPanel.sections.first { $0.rows.contains(where: \.selected) }
        let several = (computer?.rows.count ?? 0) > 1
        return updateActions.card(remote, target: target, name: several ? computer?.onlyWorking?.name : current?.name ?? "",
                                  scope: updateScope, defaults: updateDefaults)
    }

    func submit(_ request: UpdateCard.Request) {
        guard request.target == target, request.command.line != nil, !updateActions.alreadySent(request),
              let tag = run(request.command, for: request.target) else { return }
        updateActions.record(request, tag: tag)
    }

    func lookAgain() {
        if let remote { updateActions.lookAgain(remote, scope: updateScope, defaults: updateDefaults, owner: target) }
        refreshRemote()
    }
}
