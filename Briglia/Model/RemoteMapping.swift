import Foundation

/// Between the computer's `state` document and requests (`RemoteDesk`,
/// `RemoteState`, `PhoneCommand`) and the screens' types (`StatusSnapshot`,
/// `AssistantSettings`, `RemoteView`). Pure; `LiveLink` uses it, the model's
/// tests test it.
///
/// One rule throughout: **nothing is shown as known before the computer said
/// it.** A setting the document did not carry keeps the screen's neutral
/// value, and the screens on the real link layer say "reading from your
/// computer" until a document arrived (`RemoteView.loaded`).
enum RemoteMapping {
    // MARK: Reading

    static func view(_ report: RemoteDesk.Report, notAsked: (UUID) -> Bool = { _ in false }) -> RemoteView {
        var view = RemoteView()
        view.reading = report.asking
        if let stateAt = report.stateAt { view.asOf = Date(timeIntervalSince1970: Double(stateAt) / 1000) }
        if let asked = report.stateAskedAt { view.stateAskedAt = Date(timeIntervalSince1970: Double(asked) / 1000) }
        if let state = report.state {
            view.loaded = true
            view.settings = state.settings
            view.status = state.status
            if let status = state.status {
                view.working = status.working
                view.steps = status.steps
                view.background = status.background
                view.stopping = status.stopping
                view.waitingSettings = status.waitingSettings
                view.memoryLine = status.memory
                view.version = status.version
                view.update = status.update
                view.route = status.route
            }
            if let settings = state.settings {
                view.route = settings.route
                view.webReading = settings.webReading
                view.keepAllSummaries = settings.keepSummaries == "all"
                view.assistantName = settings.assistantName
            }
            view.phones = (state.phones ?? []).enumerated().map { position, phone in
                RemoteView.Phone(
                    name: phone.name, pairedAt: phone.pairedAt > 0 ? Date(timeIntervalSince1970: Double(phone.pairedAt)) : nil,
                    thisPhone: phone.thisPhone, connected: phone.connected, position: position)
            }
            if let hosts = state.hosts, hosts.applies, let model = hosts.model {
                view.hosts = RemoteView.Hosts(model: model, presetHost: hosts.presetHost, choices: hosts.choices, hosts: hosts.hosts, state: hosts.state, basis: hosts.basis)
            }
            if let models = state.models {
                view.models = models.list.map { ModelOption(id: $0.id, name: $0.label, note: "") }
                view.otherModelAllowed = models.otherAllowed
            }
            view.omitted = state.omitted
            view.providerEntries = state.providers ?? []
            view.servers = state.servers ?? []
            view.serversUnreadable = state.serversUnreadable
            let chatGPT = state.providers?.first { $0.id == "chatgpt" }
            view.chatGPTLogins = chatGPT?.logins ?? []
            view.signIn = chatGPT?.signIn
        }
        view.hostPicker = report.hostPicker
        let active = view.status?.updates?.active != nil
        view.presses = report.records.map { record in
            let updating = record.updating ?? active
            return RemoteView.Press(
                id: record.tag, ask: record.ask, at: Date(timeIntervalSince1970: Double(record.at) / 1000),
                outcome: record.expired && record.phase == .notKnown ? .expired : outcome(record.phase, updating: updating),
                settledAt: record.settledAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }, reply: record.reply, updating: updating)
        }
        return view
    }

    static func outcome(_ phase: RemoteDesk.Phase, updating: Bool = false) -> RemoteView.Press.Outcome {
        switch phase {
        case .waiting: return .waiting
        case .done(true, let code, let lines): return .done(code: code, lines: lines)
        case .done(false, let code, let lines): return .refused(code: code, text: words(for: code, updating: updating), lines: lines ?? [])
        case .refused(let code): return .refused(code: code, text: words(for: code, updating: updating), lines: [])
        case .notKnown: return .notKnown
        case .notSent: return .notSent
        case .unsure: return .unsure
        case .noAnswer: return .noAnswer
        }
    }

    // MARK: Host picker (plan §3.1, §8.7)

    /// What the Hosted by page marks as the current choice.
    struct HostCurrent: Equatable {
        /// The company row (by slug) that is the current choice.
        var row: String?
        var recommended = false
        var automatic = false
        /// A note under the choices (the app's words).
        var note: String?
        /// A current choice no row stands for (a full tag, several hosts, a
        /// legacy value): shown, never selectable.
        var line: String?
    }

    /// The current choice from the computer's host state and the effective
    /// pin **by slug** (never by a display name). `pinned` and `rows` come
    /// from a listing of the same model, or are empty.
    static func hostCurrent(state: String?, pinned: [String], pinnedTruncated: Bool, rows: [RemoteState.HostRow], hosts: [String],
                            presetHost: String? = nil) -> HostCurrent {
        let preset = rows.first { $0.preset }?.slug
        var out = HostCurrent()
        func mark(_ slugs: [String]) -> Bool {
            guard slugs.count == 1, !pinnedTruncated, let slug = slugs.first else { return false }
            if slug == preset { out.recommended = true; return true }
            if rows.contains(where: { $0.slug == slug }) { out.row = slug; return true }
            return false
        }
        func current(_ values: [String]) -> String {
            String(format: L("Current choice: %@ (set on your computer)"), values.joined(separator: ", ") + (pinnedTruncated ? "…" : ""))
        }
        switch state {
        case "user_host"?:
            if !mark(pinned) { out.line = current(pinned.isEmpty ? hosts : pinned) }
        case "auto_pinned"?:
            if !mark(pinned) {
                // No list (or a failed one) to tell the preset company by
                // slug: the document names the pinned company and the preset
                // company by name.
                if pinned.isEmpty || (rows.isEmpty && presetHost != nil && hosts == [presetHost!]) { out.recommended = true }
                else { out.line = current(pinned) }
            }
        case "user_automatic"?:
            out.automatic = true
            out.note = L("Chosen by OpenRouter: your choice.")
        case "released"?:
            out.automatic = true
            out.note = String(format: L("%@ stopped running this model."), hosts.joined(separator: ", "))
        case "none"?:
            out.automatic = true
        case "auto_unavailable"?:
            out.automatic = true
            out.note = L("The recommended company was not applied. Tap Recommended to try again.")
        case "upgrade_pending"?:
            if pinned.isEmpty { out.automatic = true } else if !mark(pinned) { out.line = current(pinned) }
            out.note = L("The recommended company is being applied.")
        case "corrupt"?, "unsupported"?:
            out.note = L("Saved choices couldn't be read. Choose again.")
        case "pending_legacy"?:
            out.line = current(pinned.isEmpty ? hosts : pinned)
        default:
            break
        }
        return out
    }

    /// What the Hosted by page shows, from one coherent view (round-1
    /// finding 3): the company rows and their marks come only from a listing
    /// of exactly the displayed document's model and basis; otherwise the
    /// current choice is the displayed document's own, read-only, and a list
    /// of another view is shown without marks.
    struct HostPage: Equatable {
        /// The rows shown (the preset company is Recommended, not a row).
        var rows: [RemoteState.HostRow] = []
        /// The rows' figures come from a listing of the displayed view.
        var rowsCurrent = false
        var current = HostCurrent()
        var presetRow: RemoteState.HostRow?
        var legacy = false
        /// The listing came back without rows (failed, timed out, malformed).
        var listFailed = false
        var noAnswer = false
        var updating = false
        /// A listing with rows for the displayed model (the empty-list words
        /// are said only of it: round 2, note 2).
        var listedForModel = false
    }

    static func hostPage(_ view: RemoteView) -> HostPage {
        var page = HostPage()
        guard let hosts = view.hosts else { return page }
        let picker = view.hostPicker
        let listing = picker.listing.flatMap { $0.applies && $0.model == hosts.model ? $0 : nil }
        let sameView = listing.map { $0.basis == hosts.basis } ?? false
        let rows = listing?.listing == "ok" ? listing?.rows ?? [] : []
        page.rows = rows.filter { !$0.preset }
        page.presetRow = rows.first { $0.preset }
        page.rowsCurrent = sameView
        page.current = hostCurrent(state: hosts.state, pinned: sameView ? listing?.pinned ?? [] : [],
                                   pinnedTruncated: sameView ? listing?.pinnedTruncated ?? false : false,
                                   rows: sameView ? rows : [], hosts: hosts.hosts, presetHost: hosts.presetHost)
        page.legacy = picker.legacy
        page.listFailed = listing.map { ($0.listing != nil && $0.listing != "ok") || $0.listingMalformed } ?? false
        page.noAnswer = picker.listingNoAnswer
        page.listedForModel = listing?.listing == "ok"
        page.updating = picker.refreshing || picker.waiting
        return page
    }

    /// A choice the computer saved as waiting (`pending`) whose effect a
    /// document asked after its answer now shows: its note says it applied.
    static func hostPressApplied(_ press: RemoteView.Press, view: RemoteView) -> Bool {
        guard case .done(let code, _) = press.outcome, code == "pending", case .route(let change) = press.ask,
              case .host(let value) = change.change, let hosts = view.hosts, let asked = view.stateAskedAt,
              let settled = press.settledAt, asked > settled,
              // (Codex round 2, note 1) a reading of another model proves nothing about this one.
              hosts.model == change.expect.model else { return false }
        switch value {
        case "automatic": return hosts.state == "user_automatic"
        case "default": return hosts.state == "auto_pinned"
        default:
            let listing = view.hostPicker.listing
            let pinned = listing?.model == hosts.model && listing?.basis == hosts.basis ? listing?.pinned ?? [] : []
            return hosts.state == "user_host" && (pinned == [value] || hosts.hosts.map { $0.lowercased() } == [value])
        }
    }

    /// What a company's row sends (rule P1): the preset company is
    /// Recommended and is always asked for as `default`, never by name.
    static func hostChoiceValue(_ row: RemoteState.HostRow) -> String { row.preset ? "default" : row.slug }

    /// The Provider screen's "Hosted by" subtitle, from the ordinary
    /// document (no network).
    static func hostedBySubtitle(_ hosts: RemoteView.Hosts) -> String? {
        let names = hosts.hosts.joined(separator: ", ")
        switch hosts.state {
        case "auto_pinned"?: return names.isEmpty ? nil : String(format: L("%@ · recommended"), names)
        case "user_host"?: return names.isEmpty ? nil : String(format: L("%@ · your choice"), names)
        case "user_automatic"?, "released"?, "none"?, "auto_unavailable"?: return L("Chosen by OpenRouter")
        case "upgrade_pending"?: return L("Being applied…")
        case "corrupt"?, "unsupported"?: return L("Not readable: choose again")
        default: return nil
        }
    }

    /// A price in micro-USD per million tokens, in the locale's way
    /// ("$0.13", IT "$0,13"); a tiny price keeps two significant digits.
    static func price(_ micro: Int64, locale: Locale = .current) -> String {
        let value = Double(micro) / 1_000_000
        let format = FloatingPointFormatStyle<Double>.number.locale(locale)
        let text: String
        if value == 0 { text = 0.0.formatted(format.precision(.fractionLength(0))) }
        else if value >= 0.01 { text = value.formatted(format.precision(.fractionLength(2))) }
        else { text = value.formatted(format.precision(.significantDigits(2))) }
        return "$" + text
    }

    /// One company row's figures, in the app's words.
    static func hostFigures(_ row: RemoteState.HostRow, locale: Locale = .current) -> [String] {
        var parts: [String] = []
        if let input = row.inMicro, let output = row.outMicro {
            parts.append(String(format: L("%@ in · %@ out per 1M tokens"), price(input, locale: locale), price(output, locale: locale)))
        }
        if let cache = row.cacheMicro { parts.append(String(format: L("cache %@"), price(cache, locale: locale))) }
        if let uptime = row.uptimeBP {
            let percent = (Double(uptime) / 100).formatted(FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(1)))
            parts.append(String(format: L("%@%% up"), percent))
        }
        if let context = row.context { parts.append(String(format: L("context %@"), contextText(context))) }
        if let speed = row.speedTPS { parts.append(String(format: L("about %lld tokens/s"), speed)) }
        if row.degraded { parts.append(L("slower than usual")) }
        return parts
    }

    /// "1M", "131K", "512".
    static func contextText(_ tokens: Int64) -> String {
        if tokens >= 1_000_000, tokens % 1_000_000 == 0 { return "\(tokens / 1_000_000)M" }
        if tokens >= 1_000 { return "\(tokens / 1_000)K" }
        return "\(tokens)"
    }

    /// The app's own words for the computer's codes (its result lines are
    /// English: the computer's detail, shown below these).
    static func words(for code: String, updating: Bool) -> String {
        if code == "busy", updating { return L("Briglia is updating, try again in a moment.") }
        return words(for: code)
    }

    static func words(for code: String) -> String {
        switch code {
        case "stale": return L("Your settings were changed on the computer meanwhile, so nothing was changed. Look again and try once more.")
        case "superseded": return L("A newer change replaced this one, so nothing was changed.")
        case "unsupported": return L("This can't be changed from the phone.")
        case "unknown_command", "bad_argument", "bad_request": return L("Your computer did not accept this request.")
        case "revoked": return L("This phone's connection changed before it was done, so nothing was done.")
        // (Fourth slice) the computer's closed codes for keys, servers and
        // sign-in: never a provider's own text.
        case "key_refused": return L("The provider did not accept this key. Check that you copied all of it and that it is still active.")
        case "no_credit": return L("The provider says the account has no credit left, or too many requests were made.")
        case "model_unavailable": return L("That model is not available with this key or at this address.")
        case "timed_out": return L("The provider did not answer in time. Try again in a moment.")
        case "unreachable": return L("Your computer could not reach the provider or the address.")
        case "exists": return L("This provider has a key already. Replace it instead.")
        case "not_found": return L("Your computer no longer has this. Look again.")
        case "insecure_address": return L("A key is only sent to an https address or to one on your own network.")
        case "bad_name": return L("Choose another name for this server.")
        case "servers_full": return L("Your computer has as many servers as it keeps. Remove one first.")
        case "servers_damaged": return L("Your computer could not read its list of servers. Look at it on the computer.")
        case "busy": return L("Your computer is busy with something that cannot be interrupted. Try again in a moment.")
        case "already_waiting": return L("A sign-in is already waiting. Finish or cancel it first.")
        case "bad_address": return L("That is not the address the sign-in ended on. Copy the whole address from the browser and paste it again.")
        case "plan_usage_off": return L("Signed in, but this ChatGPT plan cannot be used for this.")
        case "browser_error": return L("The sign-in page reported an error. Start again.")
        case "expired": return L("The sign-in took too long and stopped. Start again.")
        case "cancelled": return L("The sign-in was cancelled.")
        case "switch_first": return L("This is the provider in use and the only other one is ChatGPT. Switch to ChatGPT first, then remove it.")
        case "last_provider": return L("This is the only provider. Add another one before removing it.")
        case "conflict": return L("This request was sent twice in different forms, so nothing was done.")
        // (Host picker) a named company's own refusals.
        case "host_not_served": return L("That company doesn't run this model any more. The list was refreshed.")
        case "host_unverified": return L("OpenRouter can't confirm that company for this model, so nothing was changed.")
        case "listing_failed": return L("Couldn't check with OpenRouter, so nothing was changed. Try again.")
        case "hosts_full": return L("Your computer remembers a choice for too many models. Forget one on the computer.")
        default: return L("Your computer did not do this.")
        }
    }

    /// The Status page's values from the computer's document. The relays
    /// are the phone's own. Spending: the document has no figures (the
    /// Spending page asks for them).
    /// (Round 2, RR3) what the assistant is doing, for every surface (the
    /// chat's header, Settings, Status, the list of assistants): offline when
    /// no session is open; working or idle only as the computer's last
    /// reading said; **not known** before the first reading and when the
    /// reading does not say.
    /// (Media slice) `connecting`: not online, within the grace period
    /// (`ConnectionGrace`): `.connecting` instead of `.offline`.
    static func assistantState(online: Bool, connecting: Bool = false, offlineSince: Date, status: RemoteState.Status?, stateAt: Int64?) -> AssistantState {
        guard online else { return connecting ? .connecting : .offline(since: offlineSince) }
        switch status?.working {
        case true?:
            guard let at = stateAt else { return .unknown }
            return .working(step: status?.steps.last ?? "", since: Date(timeIntervalSince1970: Double(at) / 1000))
        case false?: return .idle
        case nil: return .unknown
        }
    }

    /// (Round 3, R3-2) the real link layer's status: the computer's, through
    /// `status`, while the phone is paired with the assistant; without a
    /// pairing (a plain unpair with Status open, a kept chat) the same
    /// unmeasured snapshot as before the first reading, never the sample
    /// data's defaults.
    static func liveStatus(paired: Bool, view: RemoteView?, relaysOnline: Int, relaysTotal: Int) -> StatusSnapshot {
        status(paired ? view : nil, relaysOnline: paired ? relaysOnline : 0, relaysTotal: paired ? relaysTotal : 0)
    }

    static func status(_ view: RemoteView?, relaysOnline: Int, relaysTotal: Int) -> StatusSnapshot {
        var status = StatusSnapshot(memoryUsed: 0, memoryLimit: 0, relaysOnline: relaysOnline, relaysTotal: relaysTotal)
        status.memoryMeasured = false
        guard let view, view.loaded else { return status }
        status.steps = view.steps.enumerated().map { index, label in
            StatusStep(time: "", label: label, isCurrent: view.working == true && index == view.steps.count - 1)
        }
        status.jobs = view.background.map { BackgroundJob(title: $0, kind: "", running: "") }
        // (Round 1, R3) "—/250k" (no request yet) is not measured, never 0.
        if let gauge = RemoteState.gauge(view.memoryLine), let used = gauge.used {
            status.memoryUsed = used
            status.memoryLimit = gauge.limit
            status.memoryMeasured = true
        }
        status.pendingChanges = view.waitingSettings
        status.updateAvailable = nil
        return status
    }

    /// The Settings values from the computer's document. A value it did not
    /// carry stays at the neutral default (the screens show nothing as known
    /// before `loaded`).
    static func settings(_ state: RemoteState?) -> AssistantSettings {
        var settings = AssistantSettings()
        settings.userName = ""
        settings.phoneName = ""
        settings.dailyLimit = nil
        settings.monthlyLimit = nil
        settings.helperModel = ""
        settings.providerID = ""
        settings.modelID = ""
        settings.host = ""
        guard let state else { return settings }
        let route = state.settings?.route ?? state.status?.route ?? RemoteState.Route()
        settings.providerID = route.provider == "server" ? (route.server ?? "server") : (route.provider ?? "")
        settings.modelID = route.model ?? ""
        settings.effort = route.effort.flatMap(Effort.init(rawValue:)) ?? .high
        settings.host = state.hosts?.presetHost ?? ""
        guard let remote = state.settings else { return settings }
        if let keep = remote.keepSummaries {
            if keep == "all" {
                settings.keepAllSummaries = true
                settings.summariesKept = 50
            } else if let count = Int(keep) {
                settings.summariesKept = count
            }
        }
        if let value = remote.pruneBackground { settings.tidyInBackground = value }
        if let value = remote.archiveInline { settings.waitForArchiving = value }
        if let value = remote.gptPatch { settings.gptPatch = value }
        if let value = remote.freeSearch { settings.freeSearch = value }
        if let value = remote.webResearcher { settings.webResearcher = value }
        if let value = remote.helpers { settings.helpers = value }
        if let value = remote.voice { settings.transcription = value == "openai" ? .openAI : .onComputer }
        if let value = remote.updateCheck { settings.updateNotices = value }
        if let value = remote.yourName { settings.userName = value }
        return settings
    }

    /// The providers of the computer, as the Model page lists them. A
    /// provider without a key or sign-in is not one to switch to yet (adding
    /// one is the next slice).
    static func providers(_ state: RemoteState?) -> [ProviderOption] {
        guard let list = state?.providers else { return [] }
        return list.filter(\.configured).map { provider in
            let kind: ProviderKind
            switch provider.id {
            case "chatgpt": kind = .chatGPT
            case "opencode": kind = .openCode
            case "openai": kind = .openAI
            default: kind = .openRouter
            }
            // (QA-fix round) the model by its name when the computer listed
            // it (it lists the models of the provider in use), else its id.
            let model = provider.model ?? ""
            let named = state?.models.flatMap { $0.provider == provider.id ? $0.list.first { $0.id == model }?.label : nil }
            return ProviderOption(id: provider.id, kind: kind, name: name(ofProvider: provider.id), detail: named ?? model)
        }
    }

    static func name(ofProvider id: String) -> String {
        switch id {
        case "chatgpt": return "ChatGPT"
        case "opencode": return "OpenCode Go"
        case "openrouter": return "OpenRouter"
        case "openai": return "OpenAI"
        default: return id
        }
    }

    /// (Fourth slice) what a page shows of a key: never more than the four
    /// characters the computer reports.
    static func keyLine(_ set: Bool?, _ lastFour: String?) -> String {
        guard set == true else { return L("No key") }
        return lastFour.map { "••••" + $0 } ?? "••••"
    }

    // MARK: Writing

    /// The commands a change of the Settings values means: one per value
    /// that differs, in the computer's table, nothing for a value the phone
    /// cannot change. (The route goes through `RouteChange`, one change at a
    /// time: `routeChanges`.)
    /// The computer's update line (`update` in its `state` document) is
    /// the CLI's own English status text (`UpdateNoticeText.status`, at
    /// S11 9ed790d5). Each form it writes is said here in the phone's
    /// language, in sentence case; a form not known here is shown as it
    /// came. `available` is true only for "Briglia X is available": the
    /// one form in which the computer knows of an update to install, so
    /// the only one in which Status offers "Update…".
    static func updateLine(_ part: String) -> (text: String, available: Bool) {
        let line = part.trimmingCharacters(in: .whitespacesAndNewlines)
        func match(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: "^" + pattern + "$"),
                  let found = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            return (1..<found.numberOfRanges).map { index in
                Range(found.range(at: index), in: line).map { String(line[$0]) } ?? ""
            }
        }
        if line.isEmpty { return ("", false) }
        if match(#"update checks: OFF \(setting unreadable\)"#) != nil {
            return (L("Update checks are off: the setting can't be read on your computer."), false)
        }
        if match(#"update checks: off"#) != nil { return (L("Update checks are off."), false) }
        // (QA-fix round 1, R1) about successful checks: a check that was
        // tried and failed keeps the computer's last success as it was.
        if match(#"update check: never succeeded yet"#) != nil { return (L("No successful update check yet."), false) }
        if match(#"update check stale \(last success .+\)"#) != nil {
            return (L("The last successful update check is not recent."), false)
        }
        if let found = match(#"Briglia (\S+) was seen on \S+; current release information cannot be confirmed"#) {
            return (String(format: L("Briglia %@ was announced, but this can't be confirmed right now."), found[0]), false)
        }
        if let found = match(#"Briglia (\S+) published; no build for this platform yet"#) {
            return (String(format: L("Briglia %@ is out, but not yet for this computer."), found[0]), false)
        }
        if let found = match(#"Briglia (\S+) is available( \(includes security fixes\))?\. Send /upgrade to install\."#) {
            let ready = String(format: L("Version %@ is ready to install."), found[0])
            return (found[1].isEmpty ? ready : ready + " " + L("It includes security fixes."), true)
        }
        if match(#"binary up to date \(checked .+\)"#) != nil { return (L("Up to date."), false) }
        if match(#"no release information yet"#) != nil { return (L("No update information yet."), false) }
        return (line, false)
    }

    /// (QA-fix round, Q2) a key page's own words for a refusal: on
    /// OpenCode's page the computer's `bad_request` is most likely the
    /// model name, which must be one of OpenCode's (the computer does not
    /// say which part it refused: a `bad_model` code is a CLI follow-up).
    /// Nil: the general words.
    static func keyRefusalText(provider id: String, code: String) -> String? {
        guard id == "opencode", code == "bad_request" else { return nil }
        return L("Your computer did not accept this key or model name. Check the model name.")
    }

    /// (QA-fix round, Q3 option A) the computer's refusal of a server or
    /// OpenCode while it has no OpenAI key for voice and images. It sends
    /// no code of its own for it (code `refused`, one line: its menu's
    /// sentence, `MenuWorkflow.activationBlocked`, in English or Italian),
    /// so exactly these sentences are matched; any other refusal is shown as
    /// it came. "This lane" is what computers up to 0.2.86 say.
    /// tools/cli-wording-check.sh fails when the CLI says one that is not
    /// here (a distinct code is CLI follow-up C7).
    static let openAIKeyRefusals = [
        "This AI provider needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it.",
        "This lane needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it.",
        "Questo fornitore richiede una chiave API di OpenAI (Briglia la usa per leggere le pagine web). Aggiungi prima la chiave, poi sceglilo.",
    ]

    /// (Q3 option A) the app's words for a refused press, when it has its
    /// own for it; nil: as it came.
    static func refusalText(_ ask: RemoteDesk.Ask, code: String, lines: [String]) -> String? {
        guard case .route = ask, code == "refused", lines.count == 1, openAIKeyRefusals.contains(lines[0]) else { return nil }
        return L("Your computer needs its OpenAI key for voice and images before it can use this. Add it on the computer, in briglia menu.")
    }

    // MARK: ChatGPT: one account for the computer, one choice per assistant

    /// Said above ChatGPT's pages when the computer has several assistants:
    /// they share the account, a sign-in or "Use it" switches only the
    /// assistant on the screen, and a sign-out ends it for all.
    static func chatGPTSharing(_ reach: SettingsReach, assistant: String) -> String {
        String(format: L("All assistants on %1$@ share one ChatGPT account. Signing in or choosing it here changes only %2$@. Signing out affects every assistant that uses it."),
               reach.computer, assistant)
    }

    /// The computer refuses to sign out the login the assistant works with.
    static func mustSwitchBeforeSigningOut(_ login: RemoteState.Login) -> Bool {
        login.selected && login.login == "signed_in"
    }

    /// The phone signs in with the account the computer has saved; another
    /// one is chosen on the computer, which names the assistants it affects.
    static func hasSavedChatGPTAccount(_ logins: [RemoteState.Login]) -> Bool {
        logins.contains { $0.route == "official" }
    }

    /// The ChatGPT page's words for a sign-in that failed for a reason the
    /// computer's code does not name; nil: the general words.
    static func signInFailure(_ ask: RemoteDesk.Ask, code: String, accountSaved: Bool) -> String? {
        guard case .provider(let request) = ask, case .signIn(let action, _, _) = request.kind,
              code == "refused" || code == "error" else { return nil }
        switch action {
        case "start":
            return L("The sign-in could not be started from here. Try again, or sign in to ChatGPT in Briglia on the computer.")
        case "finish" where accountSaved:
            return L("The sign-in did not work. If you used a different ChatGPT account, change it first in Briglia on the computer, then try again.")
        default:
            return nil
        }
    }

    /// What the question before removing a provider or signing out says.
    static func removalConsequence(_ kind: ProviderAsk.Kind, reach: SettingsReach?) -> String {
        switch kind {
        case .signIn, .computerLogin:
            guard let reach else { return L("This sign-in is removed from your computer. To use it again, you sign in again.") }
            return String(format: L("This sign-in is removed from %@. Assistants that use it stop answering until you sign in again or choose another AI for them."), reach.computer)
        default:
            return L("If it is the provider in use, your computer switches to another one in the same step.")
        }
    }

    /// (QA-fix round, Q1) after a key was saved: use that provider now, or
    /// keep the one in use.
    enum KeyNextStep { case use, keep }

    /// (Q1) the route changes a choice after a saved key asks of the
    /// computer: "use now" is the very change tapping the provider's row
    /// asks (one), "keep" asks nothing.
    static func keyNextStep(_ step: KeyNextStep, provider id: String) -> [RouteChange.Change] {
        switch step {
        case .use: return [.provider(id)]
        case .keep: return []
        }
    }

    /// The words under the relays (Connection): one relay is not said to
    /// cover for another; several are.
    static func relaysFooter(count: Int) -> String {
        switch count {
        case 0: return L("Relays pass encrypted messages between this phone and your computer.")
        case 1: return L("The relay passes encrypted messages between this phone and your computer. While it is down, messages wait here until it is back.")
        default: return L("Relays pass encrypted messages between this phone and your computer. Several are used at once, so messages still get through when one is down.")
        }
    }

    static func commands(from old: AssistantSettings, to new: AssistantSettings) -> [PhoneCommand] {
        var out: [PhoneCommand] = []
        if new.keepAllSummaries != old.keepAllSummaries || (!new.keepAllSummaries && new.summariesKept != old.summariesKept) {
            out.append(.keepSummaries(new.keepAllSummaries ? nil : new.summariesKept))
        }
        if new.tidyInBackground != old.tidyInBackground { out.append(.pruneBackground(new.tidyInBackground)) }
        if new.waitForArchiving != old.waitForArchiving { out.append(.archiveInline(new.waitForArchiving)) }
        if new.gptPatch != old.gptPatch { out.append(.gptPatch(new.gptPatch)) }
        if new.freeSearch != old.freeSearch { out.append(.freeSearch(new.freeSearch)) }
        if new.webResearcher != old.webResearcher { out.append(.webResearcher(new.webResearcher)) }
        if new.helpers != old.helpers { out.append(.helpers(new.helpers)) }
        if new.transcription != old.transcription { out.append(new.transcription == .openAI ? .transcribeOpenAI : .transcribeLocal) }
        if new.updateNotices != old.updateNotices { out.append(.updateCheck(new.updateNotices)) }
        // (Round 2, RR4) "Your name" is read-only on the phone: a change of
        // it asks nothing.
        return out
    }

    /// The route changes a change of the Settings values means: model,
    /// effort (the provider has its own control: `AppStore.use`).
    static func routeChanges(from old: AssistantSettings, to new: AssistantSettings) -> [RouteChange.Change] {
        var out: [RouteChange.Change] = []
        if new.modelID != old.modelID, !new.modelID.isEmpty { out.append(.model(new.modelID)) }
        if new.effort != old.effort { out.append(.effort(new.effort.rawValue)) }
        return out
    }

    /// What a press is, in a few words (shown with what came of it).
    /// (QA-fix round) `serverName`/`modelName`: a server or model by the
    /// name the computer listed it under, when it did; its id otherwise.
    static func title(_ ask: RemoteDesk.Ask, serverName: (String) -> String? = { _ in nil },
                      modelName: (String) -> String? = { _ in nil }) -> String {
        switch ask {
        case .stop: return L("Stop")
        case .route(let change):
            switch change.change {
            case .provider(let id): return String(format: L("Switch to %@"), name(ofProvider: id))
            case .server(let id): return String(format: L("Switch to %@"), serverName(id) ?? id)
            case .model(let id): return String(format: L("Model: %@"), modelName(id) ?? id)
            case .effort(let effort): return String(format: L("Thinking effort: %@"), effort)
            case .host(let choice):
                // (Host picker) a named company by its slug.
                switch choice {
                case "automatic": return L("Hosted by: OpenRouter's choice")
                case "default": return L("Hosted by: Briglia's choice")
                default: return String(format: L("Hosted by: %@"), choice)
                }
            }
        case .provider(let provider):
            switch provider.kind {
            case .keyAdd(let id, _): return String(format: L("Add a key for %@"), name(ofProvider: id))
            case .keyReplace(let id, _, _): return String(format: L("Replace the key for %@"), name(ofProvider: id))
            case .serverCheck: return L("Look for the server's models")
            case .serverSave(let server, _, let name, _, _, _): return String(format: L(server == nil ? "Add %@" : "Save %@"), name)
            case .remove(let id, let server, _): return String(format: L("Remove %@"), id.map(name(ofProvider:)) ?? server ?? "")
            case .signIn(let action, _, _):
                switch action {
                case "start": return L("Sign in with ChatGPT")
                case "finish": return L("Finish signing in")
                case "cancel": return L("Cancel the sign-in")
                case "use": return L("Use this ChatGPT login")
                case "logout": return L("Sign out of ChatGPT")
                default: return L("Sign-in")
                }
            case .computerLogin(let action, _): return action == "use" ? L("Use the computer's ChatGPT login") : L("Sign out the computer's ChatGPT login")
            }
        case .command(let command):
            switch command {
            case .prune: return L("Tidy up now")
            case .spend: return L("Spending")
            case .moreToday(let dollars): return String(format: L("Allow $%d more today"), dollars)
            case .upgrade: return L("Update")
            case .upgradeAll: return L("Update Briglia")
            case .upgradeStatus, .upgradeCheck: return L("Look for an update")
            case .upgradeCancel, .upgradeCancelID: return L("Cancel the update")
            case .restart: return L("Restart")
            case .exportMind: return L("Save a memory backup on the computer")
            case .rotateAffinity: return L("Start a new session with the provider")
            case .helperModels: return L("Helper models")
            case .unpair(let name, let erase): return String(format: L(erase ? "Remove and erase %@" : "Remove %@"), name)
            default: return L("Change a setting")
            }
        }
    }
}
