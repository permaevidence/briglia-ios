import BrigliaLink
import Foundation

// Settings, Status and Stop from the phone (the app's third slice; the CLI's
// stage S8, plan §3.8). The app has no slash commands: what Telegram does
// with commands, the app does with typed requests, and only these:
//
// - `state_get` → `state`: the closed, versioned document Status and Settings
//   show (read-only on the computer: no turn, no write, not history, the
//   latest channel not moved);
// - `command` → `result`: a line of the CLI's **closed table**
//   (`PhoneCommandTable` at `2ad57185`), built here from a typed value
//   (`PhoneCommand`), never from text the user typed;
// - `route_set` → `result`: one change of provider, server, model, effort or
//   host, with `expect`, the route the screen showed (`RouteChange`);
// - `stop` → `result`;
// - `state_changed`: "read `state` again".
//
// Everything here is pure: no actor, no transport, no store. `PhoneHost`
// owns one `RemoteDesk` and drives it; the tests drive it directly.

// MARK: - The `state` document

/// The `state` document of the computer (version 1), as the app reads it.
/// Every member is optional: a section the app did not ask for, or one the
/// computer left out because it did not fit (`{"omitted": "too_large"}`,
/// listed in `omitted`), is nil. Text and integers only (the wire has no
/// fractions).
struct RemoteState: Sendable, Equatable {
    /// The route Briglia runs on, as the computer names it (and as `expect`
    /// names it back).
    struct Route: Sendable, Equatable {
        var provider: String?
        var server: String?
        /// ChatGPT only: `siwc` or `legacy`.
        var route: String?
        var model: String?
        var effort: String?
        /// OpenRouter only: the digest of the host basis.
        var basis: String?
    }

    struct Status: Sendable, Equatable {
        /// Nil: the document did not say (round 1, R3: never read as idle).
        var working: Bool?
        var steps: [String] = []
        var background: [String] = []
        /// Stopped requests that are still finishing.
        var stopping: [String] = []
        /// Settings changes that wait until Briglia is idle.
        var waitingSettings: [String] = []
        /// The computer's memory line, as it wrote it ("📊 Context: 45k/250k (18%)").
        var memory = ""
        var memoryUsed: Int?
        var memoryLimit: Int?
        var route = Route()
        var version = ""
        var update = ""
        var updates: UpdateBlock?

        /// Versions up to 0.2.83 refuse a question that says what the phone
        /// understands, and answer nothing. They sent no `updates` either.
        var ignoresQuestions: Bool {
            !version.isEmpty && updates == nil && version.compare("0.2.84", options: .numeric) == .orderedAscending
        }

        /// Versions up to 0.2.86 know no list of assistants and no AI
        /// choices in this form.
        static func hasNoList(_ version: String) -> Bool {
            !version.isEmpty && version.compare("0.2.86", options: .numeric) != .orderedDescending
        }
    }

    struct Settings: Sendable, Equatable {
        /// "1" to "50", or "all".
        var keepSummaries: String?
        var pruneBackground: Bool?
        var archiveInline: Bool?
        var gptPatch: Bool?
        /// Who reads pages: `openrouter`, `openai`, `opencode`, `chatgpt`.
        var webReading: String?
        var freeSearch: Bool?
        var webResearcher: Bool?
        var helpers: Bool?
        /// `local` or `openai`.
        var voice: String?
        var updateCheck: Bool?
        var yourName: String?
        var assistantName: String?
        var route = Route()
    }

    struct Provider: Sendable, Equatable {
        var id: String
        var configured = false
        var active = false
        var model: String?
        var effort: String?
        /// (Fourth slice; the computer's S9a) the provider's name, its
        /// opaque revision (what a replacement or removal names in
        /// `expect`), whether a key is set and its last four characters
        /// (never more), whether a change to it waits for idle.
        var name: String?
        var revision: String?
        var keySet: Bool?
        var keyLastFour: String?
        var pending: Bool?
        /// (S9b) ChatGPT only: its logins, and a sign-in in progress.
        var logins: [Login] = []
        var signIn: SignIn?
    }

    /// A ChatGPT login (`official`: Sign in with ChatGPT; `computer`: the
    /// older route, made on the computer). Never a token.
    struct Login: Sendable, Equatable {
        var route: String
        var client: String?
        var generation: Int64?
        var login: String?
        var selected = false
        var plan: String?
    }

    /// A Sign in with ChatGPT that waits or finishes.
    struct SignIn: Sendable, Equatable {
        var attempt: String
        var state: String
        var mode: String?
        var expiresAt: Int64?
        var url: String?
    }

    /// (S9a) a server of the user's own, masked.
    struct Server: Sendable, Equatable {
        var id: String
        var name: String
        var address: String
        var model: String
        var responses: Bool
        var keySet: Bool
        var keyLastFour: String?
        var revision: String
        var active: Bool
        var effort: String?
        var pending: Bool?
    }

    struct Model: Sendable, Equatable {
        var id: String
        var label: String
    }

    struct Models: Sendable, Equatable {
        var provider = ""
        var list: [Model] = []
        var otherAllowed = false
    }

    struct Hosts: Sendable, Equatable {
        var applies = false
        var model: String?
        var state: String?
        var hosts: [String] = []
        /// `default` (Briglia's host) and/or `automatic` (OpenRouter's
        /// choice); `pin` too in a listing with rows (host picker).
        var choices: [String] = []
        var presetHost: String?
        var basis: String?
        /// (Host picker) only in the answer to the listing form
        /// (`ListingAsk`): `ok`, `failed`, `timeout`; nil from a computer
        /// that does not list (it answered the ordinary section).
        var listing: String?
        /// A closed word (never the computer's text).
        var reason: String?
        var rows: [HostRow] = []
        var rowsTotal: Int64?
        /// The effective pin, by slug (at most 8 entries).
        var pinned: [String] = []
        var pinnedTruncated = false
        var lanesBypassed = false
        /// A `listing` member that is there but is not one of the known words
        /// (or not text): a malformed answer, never read as an older
        /// computer's ordinary section (§8.5).
        var listingMalformed = false
    }

    /// (Host picker) one company that runs the model, as the computer's
    /// listing gives it: integers only (micro-USD per million tokens, basis
    /// points); a member of a wrong type or out of its range is absent.
    struct HostRow: Sendable, Equatable {
        var slug: String
        var name: String
        var inMicro: Int64?
        var outMicro: Int64?
        var cacheMicro: Int64?
        var uptimeBP: Int64?
        var context: Int64?
        var degraded = false
        var preset = false
        var speedTPS: Int64?
        var latencyMs: Int64?
    }

    struct Phone: Sendable, Equatable {
        var name: String
        var pairedAt: Int64
        var thisPhone: Bool
        var connected: Bool
    }

    var id: String
    var version: Int64
    var status: Status?
    var settings: Settings?
    var providers: [Provider]?
    /// Nil when not asked; `serversUnreadable` when the computer could not read them.
    var servers: [Server]?
    var serversUnreadable = false
    var models: Models?
    var hosts: Hosts?
    var phones: [Phone]?
    var assistants: [String]?
    /// Sections the computer left out because they did not fit.
    var omitted: [String] = []

    /// The sections the app asks for, in the computer's order.
    static let sections = ["status", "settings", "providers", "servers", "models", "hosts", "assistants", "phones"]

    /// A `state` message of version 1, or nil. A member of a wrong type is
    /// read as absent, never guessed.
    static func read(_ message: ControlMessage) -> RemoteState? {
        guard message.type == .state, let id = message.requestID, let version = message.number("v"), version == 1,
              let sections = message.value("sections") else { return nil }
        var out = RemoteState(id: id, version: version)
        func section(_ name: String) -> LinkJSON? {
            guard let value = sections.member(name) else { return nil }
            if value.member("omitted")?.stringValue != nil {
                out.omitted.append(name)
                return nil
            }
            return value
        }
        if let value = section("status") { out.status = readStatus(value) }
        if let value = section("settings") { out.settings = readSettings(value) }
        if let value = section("providers") {
            out.providers = (value.member("list")?.arrayValue ?? []).compactMap { entry in
                guard let id = entry.member("id")?.stringValue else { return nil }
                var provider = Provider(
                    id: id, configured: bool(entry.member("configured")) ?? false, active: bool(entry.member("active")) ?? false,
                    model: entry.member("model")?.stringValue, effort: entry.member("effort")?.stringValue)
                provider.name = entry.member("name")?.stringValue
                provider.revision = entry.member("revision")?.stringValue
                provider.keySet = bool(entry.member("key_set"))
                provider.keyLastFour = lastFour(entry.member("key_last4")?.stringValue)
                provider.pending = bool(entry.member("pending"))
                provider.logins = (entry.member("logins")?.arrayValue ?? []).compactMap { login in
                    guard let route = login.member("route")?.stringValue else { return nil }
                    return Login(
                        route: route, client: login.member("client")?.stringValue, generation: login.member("generation")?.integerValue,
                        login: login.member("login")?.stringValue, selected: bool(login.member("selected")) ?? false,
                        plan: login.member("plan")?.stringValue)
                }
                if let signIn = entry.member("signin"), let attempt = signIn.member("attempt")?.stringValue {
                    provider.signIn = SignIn(
                        attempt: attempt, state: signIn.member("state")?.stringValue ?? "", mode: signIn.member("mode")?.stringValue,
                        expiresAt: signIn.member("expires_at")?.integerValue, url: signIn.member("url")?.stringValue)
                }
                return provider
            }
        }
        if let value = section("servers") {
            if bool(value.member("unreadable")) == true {
                out.serversUnreadable = true
                out.servers = []
            } else {
                out.servers = (value.member("list")?.arrayValue ?? []).compactMap { entry in
                    guard let id = entry.member("id")?.stringValue, let revision = entry.member("revision")?.stringValue else { return nil }
                    return Server(
                        id: id, name: entry.member("name")?.stringValue ?? id, address: entry.member("address")?.stringValue ?? "",
                        model: entry.member("model")?.stringValue ?? "", responses: entry.member("protocol")?.stringValue == "responses",
                        keySet: bool(entry.member("key_set")) ?? false, keyLastFour: lastFour(entry.member("key_last4")?.stringValue),
                        revision: revision, active: bool(entry.member("active")) ?? false, effort: entry.member("effort")?.stringValue,
                        pending: bool(entry.member("pending")))
                }
            }
        }
        if let value = section("models") {
            out.models = Models(
                provider: value.member("provider")?.stringValue ?? "",
                list: (value.member("list")?.arrayValue ?? []).compactMap { entry in
                    guard let id = entry.member("id")?.stringValue else { return nil }
                    return Model(id: id, label: entry.member("label")?.stringValue ?? id)
                },
                otherAllowed: bool(value.member("other_allowed")) ?? false)
        }
        if let value = section("hosts") {
            out.hosts = Hosts(
                applies: bool(value.member("applies")) ?? false, model: value.member("model")?.stringValue,
                state: value.member("state")?.stringValue, hosts: strings(value.member("hosts")),
                choices: strings(value.member("choices")), presetHost: value.member("preset_host")?.stringValue,
                basis: value.member("basis")?.stringValue)
            readListing(value, into: &out.hosts!)
        }
        if let value = section("phones") {
            out.phones = (value.member("list")?.arrayValue ?? []).compactMap { entry in
                guard let name = entry.member("name")?.stringValue else { return nil }
                return Phone(
                    name: name, pairedAt: entry.member("paired_at")?.integerValue ?? 0,
                    thisPhone: bool(entry.member("this_phone")) ?? false, connected: bool(entry.member("connected")) ?? false)
            }
        }
        if let value = section("assistants") { out.assistants = strings(value.member("lines")) }
        return out
    }

    /// (Host picker) the listing form's members, read strictly: a member of
    /// a wrong type is absent; a row without a slug a phone may name, or a
    /// slug seen before, is dropped; a figure out of its range is absent
    /// (the row stays).
    static func readListing(_ value: LinkJSON, into hosts: inout Hosts) {
        guard let member = value.member("listing") else { return }
        guard let word = member.stringValue, ["ok", "failed", "timeout"].contains(word) else {
            hosts.listingMalformed = true
            return
        }
        hosts.listing = word
        hosts.reason = value.member("reason")?.stringValue.flatMap { $0.utf8.count <= 32 ? $0 : nil }
        var seen = Set<String>()
        hosts.rows = (value.member("rows")?.arrayValue ?? []).prefix(40).compactMap { row in
            guard let slug = row.member("slug")?.stringValue, HostSlug.isOfferable(slug), seen.insert(slug).inserted else { return nil }
            func number(_ name: String, _ range: ClosedRange<Int64>) -> Int64? {
                guard let figure = row.member(name)?.integerValue, range.contains(figure) else { return nil }
                return figure
            }
            let name = row.member("name")?.stringValue.flatMap { $0.isEmpty || $0.utf8.count > 64 ? nil : $0 } ?? slug
            return HostRow(
                slug: slug, name: name, inMicro: number("in_micro", 0...1_000_000_000_000), outMicro: number("out_micro", 0...1_000_000_000_000),
                cacheMicro: number("cache_micro", 0...1_000_000_000_000), uptimeBP: number("uptime_bp", 0...10_000),
                context: number("context", 1...1_000_000_000), degraded: bool(row.member("degraded")) ?? false,
                preset: bool(row.member("preset")) ?? false, speedTPS: number("speed_tps", 0...1_000_000),
                latencyMs: number("latency_ms", 0...10_000_000))
        }
        hosts.rowsTotal = value.member("rows_total")?.integerValue.flatMap { $0 >= 0 ? $0 : nil }
        hosts.pinned = Array(strings(value.member("pinned")).prefix(8).filter { $0.utf8.count <= 64 })
        hosts.pinnedTruncated = bool(value.member("pinned_truncated")) ?? false
        hosts.lanesBypassed = bool(value.member("lanes_bypassed")) ?? false
    }

    /// What the phone may show of a key: four characters, never more. A
    /// longer text from the computer is not shown at all.
    static func lastFour(_ value: String?) -> String? {
        guard let value, value.count == 4 else { return nil }
        return value
    }

    static func bool(_ value: LinkJSON?) -> Bool? {
        if case .bool(let flag)? = value { return flag }
        return nil
    }

    static func strings(_ value: LinkJSON?) -> [String] {
        (value?.arrayValue ?? []).compactMap(\.stringValue)
    }

    static func readRoute(_ value: LinkJSON?) -> Route {
        Route(
            provider: value?.member("provider")?.stringValue, server: value?.member("server")?.stringValue,
            route: value?.member("route")?.stringValue, model: value?.member("model")?.stringValue,
            effort: value?.member("effort")?.stringValue, basis: value?.member("basis")?.stringValue)
    }

    static func readStatus(_ value: LinkJSON) -> Status {
        let memory = value.member("memory")?.stringValue ?? ""
        let gauge = gauge(memory)
        return Status(
            working: activity(value.member("activity")?.stringValue), steps: strings(value.member("steps")),
            background: strings(value.member("background")), stopping: strings(value.member("stopping")),
            waitingSettings: strings(value.member("waiting_settings")), memory: memory, memoryUsed: gauge?.used,
            memoryLimit: gauge?.limit, route: readRoute(value.member("route")),
            version: value.member("version")?.stringValue ?? "", update: value.member("update")?.stringValue ?? "",
            updates: UpdateBlock.read(value.member("updates")))
    }

    /// "working" or "idle"; anything else is not known.
    static func activity(_ word: String?) -> Bool? {
        switch word {
        case "working"?: return true
        case "idle"?: return false
        default: return nil
        }
    }

    static func readSettings(_ value: LinkJSON) -> Settings {
        Settings(
            keepSummaries: value.member("keep_summaries")?.stringValue, pruneBackground: bool(value.member("prune_background")),
            archiveInline: bool(value.member("archive_inline")), gptPatch: bool(value.member("gpt_patch")),
            webReading: value.member("web_reading")?.stringValue, freeSearch: bool(value.member("free_search")),
            webResearcher: bool(value.member("web_researcher")), helpers: bool(value.member("helpers")),
            voice: value.member("voice")?.stringValue, updateCheck: bool(value.member("update_check")),
            yourName: value.member("your_name")?.stringValue, assistantName: value.member("assistant_name")?.stringValue,
            route: readRoute(value.member("route")))
    }

    /// The thousands of tokens in the computer's memory line
    /// (`formatContextGaugeLine`: "📊 Context: 45k/250k (18%)", "📊 Context:
    /// —/250k" before the first request). Nil when the line is not that.
    static func gauge(_ line: String) -> (used: Int?, limit: Int)? {
        guard let colon = line.range(of: "Context:") else { return nil }
        let rest = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
        let figures = rest.split(separator: " ").first.map(String.init) ?? ""
        let parts = figures.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let limit = thousands(parts[1]) else { return nil }
        return (thousands(parts[0]), limit)
    }

    /// "45k" → 45, "45.5k" → 45, "1.2M" → 1200, "800" → 0; nil otherwise.
    static func thousands(_ text: String) -> Int? {
        var digits = text
        var scale = 0.001
        if digits.hasSuffix("k") { scale = 1; digits.removeLast() } else if digits.hasSuffix("M") { scale = 1000; digits.removeLast() }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber || $0 == "." }), let value = Double(digits) else { return nil }
        return Int(value * scale)
    }
}

// MARK: - The commands a phone may send

/// The app's controls that run a command on the computer, each one entry of
/// the CLI's closed table (`PhoneCommandTable`, `ConversationManager+
/// PhoneRequests.swift` at `2ad57185`) with the argument its control sends.
/// `line` is the exact line the table accepts; nil when an argument cannot
/// be sent (a name with a line break or a control character, or too long):
/// then nothing is sent, rather than a line the table would refuse or read
/// differently. Nothing the user types in the chat is ever a command.
enum PhoneCommand: Sendable, Equatable {
    /// Settings › Memory › Free up memory now.
    case prune
    /// Settings › Memory › Recent tasks kept in detail: 1 to 50, or nil for all.
    case keepSummaries(Int?)
    case pruneBackground(Bool)
    case archiveInline(Bool)
    case gptPatch(Bool)
    /// Settings › Web › Reading pages: `openai`, `opencode`, `openrouter`.
    case webReading(String)
    case freeSearch(Bool)
    case webResearcher(Bool)
    case helpers(Bool)
    /// Settings › Helpers › Helper models (shown, not editable).
    case helperModels
    /// Settings › Spending (read-only; with arguments `/spend` changes
    /// limits, which stays on the computer).
    case spend
    /// Settings › Spending › Allow more today: 1, 5 or 10 dollars.
    case moreToday(Int)
    case transcribeLocal
    case transcribeOpenAI
    /// Status › Update: install, look, or cancel a waiting update.
    case upgrade
    case upgradeStatus
    case upgradeCancel
    case upgradeAll(token: String, admission: String)
    case upgradeCancelID(String)
    case upgradeCheck
    case updateCheck(Bool)
    case restart
    // (Round 2, RR1 and RR4; the owner's decision of 2026-11-26) no name
    // command: the CLI's `/assistantname` and `/setname` only propose a name,
    // into one pending proposal shared by every channel, and their `confirm`
    // names no proposal (`ConversationManager+ManagedBots.swift`,
    // `ConversationManager+ControlCommands.swift` at `2ad57185`): a phone
    // cannot apply its own name safely. Both names are read-only on the phone
    // until the computer takes a typed request that names what it applies
    // (`docs/LINK_LAYER.md`, "Follow-ups for the CLI"). `allowed` refuses
    // their lines whatever makes them.
    case board
    case exportMind(lite: Bool)
    case rotateAffinity
    /// Settings › Connection › Remove a phone; `erase`: "Remove and erase",
    /// always the explicit option, never read from a name.
    case unpair(name: String, erase: Bool)

    var upgradeFamily: Bool {
        switch self {
        case .upgrade, .upgradeStatus, .upgradeCancel: return true
        default: return unifiedUpgrade
        }
    }

    /// Storage also excludes the notification switch. Its press still
    /// belongs to Settings, independently of the Status controls.
    static func excludesReplyFromChat(_ message: ControlMessage) -> Bool {
        guard message.type == .command, let line = message.text("line") else { return false }
        return line == "/upgrade" || line.hasPrefix("/upgrade ") || line.hasPrefix("/upgradecheck ")
    }

    var unifiedUpgrade: Bool {
        switch self {
        case .upgradeAll, .upgradeCancelID, .upgradeCheck: return true
        default: return false
        }
    }

    var admissionID: String? {
        guard case .upgradeAll(_, let admission) = self else { return nil }
        return admission
    }

    /// The line, through the last gate (`allowed`).
    var line: String? { rawLine.flatMap(Self.allowed) }

    /// The words of the computer that change a name, and their aliases
    /// (`ConversationManager+ControlCommands.swift` at `2ad57185`: `/setname`,
    /// `/assistantname`, `/nomeassistente`). Never sent from the phone.
    static let nameWords: Set<String> = ["/setname", "/assistantname", "/nomeassistente"]

    /// (Round 2, RR1 and RR4) the last gate of every command line: a line
    /// whose first word (any case, any spacing before it) is a name word is
    /// refused, with or without an argument, `confirm` included.
    static func allowed(_ line: String) -> String? {
        let first = line.split(whereSeparator: { $0.isWhitespace }).first.map { String($0).lowercased() } ?? ""
        return nameWords.contains(first) ? nil : line
    }

    private var rawLine: String? {
        func flag(_ word: String, _ on: Bool) -> String { "\(word) \(on ? "on" : "off")" }
        switch self {
        case .prune: return "/prune"
        case .keepSummaries(let count?):
            guard (1...50).contains(count) else { return nil }
            return "/keepsummaries \(count)"
        case .keepSummaries(nil): return "/keepsummaries all"
        case .pruneBackground(let on): return flag("/prunebackground", on)
        case .archiveInline(let on): return flag("/archiveinline", on)
        case .gptPatch(let on): return flag("/gptpatch", on)
        case .webReading(let backend):
            guard ["openai", "opencode", "openrouter"].contains(backend) else { return nil }
            return "/websearch \(backend)"
        case .freeSearch(let on): return flag("/freesearch", on)
        case .webResearcher(let on): return flag("/websubagent", on)
        case .helpers(let on): return flag("/subagents", on)
        case .helperModels: return "/subagentmodels"
        case .spend: return "/spend"
        case .moreToday(let dollars):
            guard [1, 5, 10].contains(dollars) else { return nil }
            return "/more\(dollars)"
        case .transcribeLocal: return "/transcribe_local"
        case .transcribeOpenAI: return "/transcribe_openai"
        case .upgrade: return "/upgrade"
        case .upgradeStatus: return "/upgrade status"
        case .upgradeCancel: return "/upgrade cancel"
        case .upgradeAll(let token, let admission):
            guard UpdateBlock.hex(token, length: 16), UpdateBlock.hex(admission) else { return nil }
            return "/upgrade all \(token)"
        case .upgradeCancelID(let id):
            guard UpdateBlock.hex(id) else { return nil }
            return "/upgrade cancel \(id)"
        case .upgradeCheck: return "/upgrade check"
        case .updateCheck(let on): return flag("/upgradecheck", on)
        case .restart: return "/restart"
        case .board: return "/board"
        case .exportMind(let lite): return lite ? "/exportmind lite" : "/exportmind"
        case .rotateAffinity: return "/rotateaffinity"
        case .unpair(let name, let erase):
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            // The end of a name is never read as the option: a name that is
            // itself "--erase…" is not sent, and neither is no name.
            guard !trimmed.isEmpty, !trimmed.hasPrefix("--") else { return nil }
            return Self.text("/unpair", erase ? "--erase " + trimmed : trimmed, maximum: 80)
        }
    }

    /// A word and a free-text argument, as the table reads it: one line, no
    /// control character, no space at either end, 1 to `maximum`
    /// characters, the whole line at most 512 bytes.
    private static func text(_ word: String, _ argument: String, maximum: Int) -> String? {
        let trimmed = argument.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= maximum,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else { return nil }
        let line = "\(word) \(trimmed)"
        return line.utf8.count <= 512 ? line : nil
    }

    /// Whether the command interrupts Briglia (the screen asks first).
    var interrupts: Bool {
        switch self {
        case .restart, .upgrade, .upgradeAll, .unpair: return true
        default: return false
        }
    }
}

// MARK: - Host picker: the slug grammar

/// (Host picker) a company the phone may name in `route_set host`: the
/// CLI's rule (`OpenRouterHostRows.isOfferable`): a base slug in its
/// normalized form (`[a-z0-9._-]`, 1 to 64 characters, no "/"), never one of
/// the words the computer reads as something else.
enum HostSlug {
    static let reserved: Set<String> = ["default", "automatic", "off", "auto", "none", "clear", "remembered", "forget"]
    private static let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")

    static func isOfferable(_ slug: String) -> Bool {
        !slug.isEmpty && slug.count <= 64 && slug.allSatisfy { allowed.contains($0) } && !reserved.contains(slug)
    }
}

// MARK: - A route change

/// One change of the route (plan §3.8 `route_set`): the provider, a named
/// server, the model, the thinking effort, or the OpenRouter host
/// (`default`: Briglia's host; `automatic`: OpenRouter's choice). `expect` is
/// the route of the document the screen showed: the computer compares every
/// member with what it has stored and refuses `stale` when one differs.
struct RouteChange: Sendable, Equatable {
    enum Change: Sendable, Equatable {
        case provider(String)
        case server(String)
        case model(String)
        case effort(String)
        case host(String)
    }

    var change: Change
    var expect: RemoteState.Route

    /// The request, or nil when it cannot be one (an empty value; a
    /// provider, host or effort word outside what the computer takes).
    func message(id: String) -> ControlMessage? {
        let member: LinkJSON.Member
        switch change {
        case .provider(let value):
            guard ["chatgpt", "opencode", "openrouter", "openai"].contains(value) else { return nil }
            member = .init("provider", .string(value))
        case .server(let value): member = .init("server", .string(value))
        case .model(let value): member = .init("model", .string(value))
        case .effort(let value): member = .init("effort", .string(value))
        case .host(let value):
            // (Host picker) or one company by its slug; `RemoteDesk.
            // hostRoute` builds it only for a company the listing offered.
            guard value == "default" || value == "automatic" || HostSlug.isOfferable(value) else { return nil }
            member = .init("host", .string(value))
        }
        guard let text = member.value.stringValue, !text.isEmpty else { return nil }
        var expected: [LinkJSON.Member] = []
        func add(_ name: String, _ value: String?) { if let value, !value.isEmpty { expected.append(.init(name, .string(value))) } }
        add("provider", expect.provider)
        add("server", expect.server)
        add("route", expect.route)
        add("model", expect.model)
        add("effort", expect.effort)
        add("basis", expect.basis)
        return try? ControlMessage(.routeSet, [.init("id", .string(id)), member, .init("expect", .object(expected))])
    }
}

// MARK: - The requests of one pairing

/// What the phone asked the computer and what came of it, for **one chat**
/// (`ChatScope`: the assistant, the pairing, the wipe generation). When the
/// chat changes (a wipe, a removal, "forget", a new pairing) everything here
/// goes at once: what was asked before is not shown, and an answer that comes
/// later is not taken (`turn(to:)`). Memory only: after the app restarts, a
/// numbered request the link still holds is answered, but nothing here
/// remembers asking. PhoneHost excludes update replies from the chat store.
struct RemoteDesk: Sendable {
    enum Ask: Sendable, Equatable {
        case command(PhoneCommand)
        case route(RouteChange)
        case stop
        /// (Fourth slice) providers, keys, servers, sign-in: never the secret.
        case provider(ProviderAsk)
    }

    enum Phase: Sendable, Equatable {
        /// Handed to the link; no answer yet.
        case waiting
        /// The computer's `result`. `lines` nil: its answer about the
        /// request came, its lines not (yet).
        case done(ok: Bool, code: String, lines: [String]?)
        /// The computer refused the request (its code).
        case refused(code: String)
        /// The computer started it and does not know how it ended (it
        /// restarted meanwhile); it is not run again.
        case notKnown
        /// It never left the phone.
        case notSent
        /// (Round 1, R1) its save reported a failure and the link's file
        /// could not be read back: whether it is on its way is not known
        /// yet. Settled from the file when it can be read (`settleUnsure`),
        /// or by the computer's answer.
        case unsure
        /// (Fourth slice) a question that changes nothing got no answer in
        /// time (`inquiryMilliseconds`): ask again.
        case noAnswer
    }

    struct Record: Sendable, Equatable, Identifiable {
        /// The request's id on the wire.
        let id: String
        /// The interface's own name for the press that asked.
        let tag: UUID
        let ask: Ask
        let at: Int64
        var phase: Phase
        // Capture at the first answer. A refresh between the ack and the
        // numbered result must not change the reason given for "busy".
        var updating: Bool?
        /// (Fourth slice) a `provider_result`'s status and state.
        var reply: ProviderReply?
        /// (Fourth slice, round 1, R5) not known because the phone let it
        /// expire unanswered (not because the computer said so): the
        /// computer's later answer for it still settles it.
        var expired = false
        /// (Round 2, R4) when the computer's answer settled it on this phone
        /// (milliseconds): an answer settled after a document was asked for
        /// is newer than that document.
        var settledAt: Int64?
    }

    struct Report: Sendable, Equatable {
        var operations = AssistantDesk.Report()
        var scope: ChatScope?
        var hasSeenUpdates = false
        var state: RemoteState?
        /// When `state` arrived (milliseconds).
        var stateAt: Int64?
        /// (Round 2, R4) when the `state_get` it answers was asked: the
        /// document says what was so no earlier than this (arrival time does
        /// not: a reading asked earlier may arrive later).
        var stateAskedAt: Int64?
        /// A `state_get` is on its way.
        var asking = false
        /// The connection is up, but the computer doesn't answer.
        var unanswered = false
        var records: [Record] = []
        /// (Host picker) the Hosted by page's own state.
        var hostPicker = HostPickerReport()
    }

    /// (Host picker) what the Hosted by page shows and may do.
    struct HostPickerReport: Sendable, Equatable {
        var open = false
        /// The latest listing taken (nil before one, and after the page
        /// was opened again).
        var listing: RemoteState.Hosts?
        var listingAsking = false
        var listingNoAnswer = false
        /// The authoritative reading's view (plan §10.1), if any.
        var authorityModel: String?
        var authorityBasis: String?
        /// Recommended and Let OpenRouter choose may be pressed.
        var actionsEnabled = false
        /// A listing row may be pressed (the listing has the authority's view).
        var rowsEnabled = false
        /// The listing in the slot has the authority's view.
        var listingMatches = false
        /// The computer answered the listing form with the ordinary
        /// section: it does not list companies (an older Briglia).
        var legacy = false
        /// A host change of this chat waits for its answer.
        var waiting = false
        /// The overall budget of automatic re-reads is spent (plan §10.2).
        var exhausted = false
        /// The page is reading again (no authority, a list that does not
        /// match, or the displayed document of another model).
        var refreshing = false
    }

    /// (Host picker, plan §10.1–§10.2) the phone-local causal record of the
    /// host readings of one chat: a logical sequence advanced on every send
    /// and every receipt, the readings taken (documents and listings) with
    /// the sequence of their ask and their receipt, the latest host
    /// settlement, the listing slot and the page's retry budget.
    struct HostDesk: Sendable, Equatable {
        struct Reading: Sendable, Equatable {
            var listing: Bool
            var askSeq: Int64
            var recvSeq: Int64
            /// "" when the host does not apply (another provider).
            var model: String
            var basis: String
            func sameView(_ other: Reading) -> Bool { model == other.model && basis == other.basis }
        }
        var seq: Int64 = 0
        /// The ask sequence of each document asked and not answered.
        var documentAsks: [String: Int64] = [:]
        /// The readings taken since the chat or the session changed, the
        /// newest last, at most `keptReadings`.
        var readings: [Reading] = []
        /// The receipt sequence of the latest host settlement (0: none).
        var settled: Int64 = 0
        var listingID: String?
        var listingAskSeq: Int64 = 0
        var listingAskedAt: Int64?
        var lastListingAt: Int64?
        var listing: RemoteState.Hosts?
        /// The ask sequence of the listing in the slot.
        var listingTakenAskSeq: Int64 = 0
        var listingNoAnswer = false
        var wantsListing = false
        var open = false
        var rounds = 0
        var since: Int64?
        var exhausted = false
        /// When the session closed while the budget's clock ran: offline
        /// time is not spent (`hostSessionOpened`).
        var offlineSince: Int64?
    }

    /// At most this many records are kept (the oldest finished go first).
    static let keep = 16
    /// A `state_get` that got no answer in this long is asked again.
    static let askAgainMilliseconds: Int64 = 20_000
    /// At most one `state_get` this often.
    static let askSpacingMilliseconds: Int64 = 1_000
    /// (Fourth slice) a question that changes nothing (a server check, a
    /// sign-in's status) is answered once or not at all: no answer in this
    /// long is "no answer".
    static let inquiryMilliseconds: Int64 = 45_000

    static let updatesCapability = "updates_ui"
    private var updateScopes: Set<ChatScope> = []
    var hasSeenUpdates: Bool { scope.map { updateScopes.contains($0) } ?? false }

    // Only the ordinary document advertises capabilities. Older link
    // schemas reject the extra member locally, before a request is made.
    func stateGet(id: String, sections: [String] = RemoteState.sections, build: ([LinkJSON.Member]) throws -> ControlMessage = {
        try ControlMessage(.stateGet, $0)
    }) throws -> ControlMessage {
        let fields: [LinkJSON.Member] = [
            .init("id", .string(id)), .init("sections", .array(sections.map { .string($0) })),
        ]
        if hasSeenUpdates,
           let message = try? build(fields + [.init("caps", .array([.string(Self.updatesCapability)]))]) {
            return message
        }
        return try build(fields)
    }

    private(set) var scope: ChatScope?
    private(set) var state: RemoteState?
    private(set) var stateAt: Int64?
    private(set) var stateAskedAt: Int64?
    private(set) var records: [Record] = []
    /// `state` should be read (again): the screen asked, a session opened,
    /// the computer said its settings changed.
    var wantsState = false
    /// (Round 1, note) when the last `state_get` was sent: the spacing is
    /// measured from it, whether or not it was answered.
    private(set) var lastAskAt: Int64?
    /// The `state_get`s asked in this chat and not answered (the newest
    /// last), so that an answer to an earlier one still counts.
    private(set) var asked: [(id: String, at: Int64)] = []

    /// After this long without a word from the computer it is asked for its
    /// `status` section alone. That also finds out that the word about a
    /// task's end was lost, or that nobody answers any more.
    static let quietMilliseconds: Int64 = 60_000
    /// Something sent, or that question, without a word after it: asked
    /// (once more) after this long.
    static let askSoonMilliseconds: Int64 = 5_000
    /// A computer that says nothing for this long after a relay took the
    /// question doesn't answer.
    static let answerMilliseconds: Int64 = 10_000
    /// The last thing the computer said is that it works.
    private var taskRuns = false
    private var wantsTask = false
    /// The question for the `status` section alone, while it has no answer.
    private var taskAsk: (id: String, at: Int64)?
    /// The computer's last word, or the start of the connection.
    private var heardAt: Int64 = 0
    /// Since then: the first question and the first thing the person sent,
    /// and when a relay took each of the questions.
    private var silentSince: Int64?
    private var sentAt: Int64?
    private var questions: Set<String> = []
    private var taken: [String: Int64] = [:]
    /// It answered a question through this connection. One that never does
    /// is not called gone.
    private var answersHere = false
    /// It doesn't answer, although a relay took more than one question.
    private(set) var unanswered = false

    var operations = AssistantDesk()

    var report: Report {
        Report(operations: operations.report, scope: scope, hasSeenUpdates: hasSeenUpdates, state: state, stateAt: stateAt, stateAskedAt: stateAskedAt, asking: !asked.isEmpty, unanswered: unanswered, records: records,
               hostPicker: hostPickerReport)
    }

    /// (Host picker) the readings, the settlement fence, the listing slot
    /// and the page's budget.
    private(set) var host = HostDesk()

    /// The chat of this moment. Another one than before (or none): what was
    /// asked and answered in the one before is dropped. True: it changed.
    @discardableResult
    mutating func turn(to next: ChatScope?) -> Bool {
        guard next != scope else { return false }
        operations = AssistantDesk()
        scope = next
        state = nil
        stateAt = nil
        stateAskedAt = nil
        records = []
        asked = []
        lastAskAt = nil
        wantsState = next != nil
        taskRuns = false
        wantsTask = false
        taskAsk = nil
        answersHere = false
        unanswered = false
        waitAgain(now: 0)
        // (Host picker) nothing read in the chat before counts; the page
        // stays open and starts a new budget.
        let open = host.open
        host = HostDesk()
        host.open = open
        return true
    }

    /// Whether a `state_get` may go now.
    func shouldAsk(now: Int64) -> Bool {
        guard scope != nil else { return false }
        // (Host picker, plan §10.2) nothing is sent while the open page's
        // budget is spent: not the loop's asks, not the ordinary ones.
        if host.open, host.exhausted { return false }
        if let lastAskAt, now - lastAskAt < Self.askSpacingMilliseconds { return false }
        if let last = asked.last, !wantsState { return now - last.at >= Self.askAgainMilliseconds }
        return wantsState
    }

    /// The `state_get` of this moment: its id was given to the link.
    mutating func asking(_ id: String, now: Int64) {
        wantsState = false
        // The whole document says it too.
        wantsTask = false
        taskAsk = nil
        silentSince = silentSince ?? now
        questions.insert(id)
        lastAskAt = now
        asked.append((id, now))
        if asked.count > 4 { asked.removeFirst(asked.count - 4) }
        host.seq += 1
        host.documentAsks[id] = host.seq
        host.documentAsks = host.documentAsks.filter { entry in asked.contains { LinkText.same($0.id, entry.key) } }
    }

    // MARK: Working or free

    /// The computer said that a task began or ended. The first is on the
    /// screen at once, and only what the task does is asked; after the
    /// second everything is read once more.
    mutating func took(working: Bool, now: Int64) {
        guard scope != nil else { return }
        // The steps on the screen are those of the task before.
        if working, state?.status?.working != true { state?.status?.steps = [] }
        state?.status?.working = working
        taskRuns = working
        if working { wantsTask = true } else { wantsState = true }
    }

    /// Whether the `status` section alone may be asked now: after a word
    /// that a task began (never beside a question for the whole document),
    /// and while the app is `inFront` as soon as the computer is silent.
    func shouldAskTask(now: Int64, inFront: Bool) -> Bool {
        guard scope != nil, state != nil, !wantsState, !(host.open && host.exhausted) else { return false }
        if let last = lastAskAt, now - last < Self.askSpacingMilliseconds { return false }
        if wantsTask, asked.isEmpty { return true }
        guard inFront else { return false }
        let last = max(heardAt, lastAskAt ?? 0)
        if unanswered { return now - last >= Self.quietMilliseconds }
        // Once more soon, because one lost question says nothing.
        if !questions.isEmpty { return now - last >= (questions.count == 1 ? Self.askSoonMilliseconds : Self.askAgainMilliseconds) }
        if let sentAt, now - sentAt >= Self.askSoonMilliseconds { return true }
        return now - heardAt >= Self.quietMilliseconds
    }

    mutating func askingTask(_ id: String, now: Int64) {
        wantsTask = false
        taskAsk = (id, now)
        lastAskAt = now
        silentSince = silentSince ?? now
        questions.insert(id)
    }

    // MARK: Does the computer answer?

    /// Anything at all arrived from it.
    mutating func heard(now: Int64) {
        // What it was asked meanwhile is asked again.
        if unanswered { wantsState = true }
        unanswered = false
        waitAgain(now: now)
    }

    /// The connection or the app in front began anew: so does every wait.
    mutating func waitAgain(now: Int64) {
        heardAt = now
        silentSince = nil
        sentAt = nil
        questions = []
        taken = [:]
        if unanswered { wantsTask = true }
    }

    /// The person sent something. It has a receipt of its own.
    mutating func sent(now: Int64) { sentAt = sentAt ?? now }

    /// A relay has the question: from now on an answer can be expected.
    mutating func relayTook(question id: String, now: Int64) {
        if questions.contains(id), taken[id] == nil { taken[id] = now }
    }

    /// The app is in front and the connection up. Two questions were taken
    /// by a relay and had their time, and nothing at all came back.
    mutating func judgeSilence(now: Int64) {
        guard answersHere, !unanswered, taken.count > 1, let first = taken.values.min(), let last = taken.values.max(),
              now - first >= Self.answerMilliseconds, now - last >= Self.askSoonMilliseconds else { return }
        unanswered = true
        asked = []
        taskAsk = nil
    }

    /// Questions without any answer for the usual time: whether the task
    /// still runs is not known any more. It is still asked about.
    mutating func expireTask(now: Int64) {
        guard taskRuns, let silentSince, now - silentSince >= Self.inquiryMilliseconds else { return }
        state?.status?.working = nil
    }

    /// A `state` arrived. Taken only as the answer to a `state_get` of this
    /// chat (its id); the newest answer wins. True: taken.
    @discardableResult
    mutating func took(state message: ControlMessage, now: Int64) -> Bool {
        if let ask = taskAsk, let id = message.requestID, LinkText.same(ask.id, id) {
            guard let status = RemoteState.read(message)?.status else { return false }
            taskAsk = nil
            state?.status = status
            taskRuns = status.working == true
            answersHere = true
            heard(now: now)
            return true
        }
        guard scope != nil, let id = message.requestID, let index = asked.firstIndex(where: { LinkText.same($0.id, id) }),
              let read = RemoteState.read(message) else { return false }
        // This one and every earlier ask are answered (an earlier answer
        // arriving later is not newer than this one).
        let askedAt = asked[index].at
        let askSeq = host.documentAsks[asked[index].id]
        asked.removeFirst(index + 1)
        host.documentAsks = host.documentAsks.filter { entry in asked.contains { LinkText.same($0.id, entry.key) } }
        if let scope, read.status?.updates != nil { updateScopes.insert(scope) }
        if let status = read.status {
            operations.computer(ignoresQuestions: status.ignoresQuestions,
                                hasNoList: RemoteState.Status.hasNoList(status.version))
        }
        state = read
        stateAt = now
        stateAskedAt = askedAt
        taskRuns = read.status?.working == true
        answersHere = true
        heard(now: now)
        host.seq += 1
        if let askSeq, let hosts = read.hosts { addReading(listing: false, askSeq: askSeq, hosts) }
        return true
    }

    /// A numbered request was handed to the link (or could not be).
    mutating func asked(_ ask: Ask, id: String, tag: UUID, now: Int64, sent: Bool) {
        asked(ask, id: id, tag: tag, now: now, phase: sent ? .waiting : .notSent)
    }

    /// (Round 1, R1) with what is known of it: waiting (in the link's file),
    /// not sent (proven absent), or not known yet.
    mutating func asked(_ ask: Ask, id: String, tag: UUID, now: Int64, phase: Phase) {
        records.append(Record(id: id, tag: tag, ask: ask, at: now, phase: phase))
        host.seq += 1
        trim()
    }

    /// (Round 1, R1) the link's file could be read: a request whose save was
    /// not known is waiting when the file holds it, and was not sent when it
    /// does not (an answer that comes later still settles it).
    mutating func settleUnsure(waiting itemIDs: Set<String>) {
        for index in records.indices where records[index].phase == .unsure {
            records[index].phase = itemIDs.contains(where: { LinkText.same($0, records[index].id) }) ? .waiting : .notSent
        }
    }

    /// The computer's `result`, from the phone's numbered stream. True: it
    /// answered a request of this chat that was still waiting for its lines.
    @discardableResult
    mutating func took(result message: ControlMessage, now: Int64? = nil) -> Bool {
        guard message.type == .result || message.type == .providerResult, let id = message.requestID,
              let index = records.firstIndex(where: { LinkText.same($0.id, id) }) else { return false }
        let ok = message.flag("ok") ?? false
        let code = message.text("code") ?? ""
        let lines = RemoteState.strings(message.value("lines"))
        switch records[index].phase {
        case .waiting, .done(_, _, .none), .unsure, .notSent, .noAnswer, .notKnown where records[index].expired:
            // (Round 1, R1) the computer's answer is the truth also about a
            // request this phone could not tell was sent; (fourth slice) and
            // about a question that got no answer in time.
            if records[index].updating == nil { records[index].updating = state?.status?.updates?.active != nil }
            records[index].phase = .done(ok: ok, code: code, lines: lines)
            records[index].settledAt = now ?? records[index].at
            settledHost(records[index])
            if message.type == .providerResult {
                // A `provider_result` has no lines (the computer never
                // forwards a provider's text): its status and state.
                records[index].reply = ProviderReply(status: message.text("status"), state: message.value("state"))
            }
            return true
        default:
            return false
        }
    }

    /// (Fourth slice) questions that changed nothing and got no answer in
    /// time say so.
    mutating func expireInquiries(now: Int64) {
        if host.listingID != nil, let at = host.listingAskedAt, now - at >= Self.inquiryMilliseconds {
            host.listingID = nil
            host.listingNoAnswer = true
        }
        for index in records.indices where records[index].phase == .waiting {
            guard case .provider(let ask) = records[index].ask, ask.isInquiry,
                  now - records[index].at >= Self.inquiryMilliseconds else { continue }
            records[index].phase = .noAnswer
        }
    }

    /// The computer's answer about a request (an `ack` with its id).
    @discardableResult
    mutating func took(outcome itemID: String, state word: String, ok: Bool?, code: String?, now: Int64? = nil) -> Bool {
        guard let index = records.firstIndex(where: { LinkText.same($0.id, itemID) }),
              [.waiting, .unsure, .notSent].contains(records[index].phase) else {
            return false
        }
        if LinkText.same(word, "result") {
            records[index].phase = .done(ok: ok ?? false, code: code ?? "", lines: nil)
        } else if LinkText.same(word, "refused") {
            records[index].phase = .refused(code: code ?? "refused")
        } else if LinkText.same(word, "uncertain") {
            records[index].phase = .notKnown
        } else if LinkText.same(word, "expired") {
            // (Fourth slice) a request with a secret whose lifetime ended
            // unanswered on the phone; it may still run if a copy arrives in
            // time: not known, until the computer's answer comes (R5).
            records[index].phase = .notKnown
            records[index].expired = true
        } else if LinkText.same(word, "stale") || LinkText.same(word, "conflict") {
            // (Fourth slice) the computer did not run it (another
            // generation; another request under the same id).
            records[index].phase = .refused(code: word.lowercased())
        } else {
            // "in_progress", "not_saved", "accepted" … settle nothing here:
            // the link keeps the request and sends it again.
            return false
        }
        records[index].updating = state?.status?.updates?.active != nil
        records[index].settledAt = now ?? records[index].at
        settledHost(records[index])
        return true
    }

    /// (Round 1, note) when all sixteen records wait, the oldest is dropped
    /// from the book: the link still holds it, but its answer has no
    /// corresponding press to display (limit 48).
    private mutating func trim() {
        while records.count > Self.keep {
            if let finished = records.firstIndex(where: { $0.phase != .waiting }) {
                records.remove(at: finished)
            } else {
                records.removeFirst()
            }
        }
    }

    // MARK: Host picker (plan §10.1–§10.2)

    /// Readings kept (the settlement fence is kept apart, as one number).
    static let keptReadings = 8
    /// At most this many automatic refresh rounds per budget…
    static let hostRounds = 4
    /// …and this long since the page lost authority.
    static let hostBudgetMilliseconds: Int64 = 60_000

    private static func isHostChange(_ record: Record) -> Bool {
        if case .route(let change) = record.ask, case .host = change.change { return true }
        return false
    }

    /// A host change of this chat settled (any code): every reading asked
    /// before this receipt loses its authority.
    private mutating func settledHost(_ record: Record) {
        host.seq += 1
        if Self.isHostChange(record) { host.settled = host.seq }
    }

    /// A reading taken: its view, the sequence of its ask and of this
    /// receipt (`host.seq`, already advanced for it).
    private mutating func addReading(listing: Bool, askSeq: Int64, _ hosts: RemoteState.Hosts) {
        let applies = hosts.applies && hosts.model != nil && hosts.basis != nil
        host.readings.append(HostDesk.Reading(
            listing: listing, askSeq: askSeq, recvSeq: host.seq,
            model: applies ? hosts.model ?? "" : "", basis: applies ? hosts.basis ?? "" : ""))
        if host.readings.count > Self.keptReadings { host.readings.removeFirst(host.readings.count - Self.keptReadings) }
    }

    /// The authoritative reading: the most recently received one that is
    /// causally after every host settlement, and after every other kept
    /// reading whose view differs (R causally after E iff R.askSeq >
    /// E.recvSeq). Nil: no authority; nil too when the host does not apply.
    var hostAuthority: HostDesk.Reading? {
        for reading in host.readings.reversed() {
            guard reading.askSeq > host.settled else { continue }
            let after = host.readings.allSatisfy { other in
                other.recvSeq == reading.recvSeq || other.sameView(reading) || reading.askSeq > other.recvSeq
            }
            if after { return reading.model.isEmpty ? nil : reading }
        }
        return nil
    }

    /// A host change of this chat is on its way (no double taps).
    var hostWaiting: Bool {
        records.contains { Self.isHostChange($0) && ($0.phase == .waiting || $0.phase == .unsure) }
    }

    /// The computer answered the listing form with the ordinary section.
    var hostLegacy: Bool {
        guard let listing = host.listing else { return false }
        return listing.applies && listing.listing == nil && !listing.listingMalformed
    }

    /// The displayed document is of the authority's model (a choice is
    /// never enabled under another model's name, round-1 finding 3).
    var hostDisplayAgrees: Bool {
        guard let authority = hostAuthority else { return false }
        return state?.hosts?.model == authority.model
    }

    /// The listing in the slot has exactly the authority's view, and was
    /// asked after the latest host settlement (a choice refused or applied
    /// retires the list it was made from, even when nothing changed: a
    /// company that stopped running the model is not offered again from it).
    var hostListingMatches: Bool {
        guard let authority = hostAuthority, let listing = host.listing, listing.listing != nil,
              host.listingTakenAskSeq > host.settled else { return false }
        return listing.model == authority.model && listing.basis == authority.basis
    }

    /// The page has what it needs: authority and a listing with its view
    /// (any answer of the listing form, rows or not), or authority alone
    /// from a computer that does not list.
    var hostRecovered: Bool {
        hostAuthority != nil && hostDisplayAgrees && (hostListingMatches || hostLegacy)
    }

    /// The request for a host press, with the authority's basis, or nil
    /// when it may not be made now (no authority, a host change waiting,
    /// the budget spent; for a company, one the matching listing offered).
    func hostRoute(_ value: String) -> RouteChange? {
        guard let authority = hostAuthority, hostDisplayAgrees, !hostWaiting, !(host.open && host.exhausted) else { return nil }
        if value != "default" && value != "automatic" {
            guard HostSlug.isOfferable(value), hostListingMatches, host.listing?.listing == "ok",
                  host.listing?.rows.contains(where: { $0.slug == value }) == true else { return nil }
        }
        let expect = RemoteState.Route(provider: "openrouter", model: authority.model, basis: authority.basis)
        return RouteChange(change: .host(value), expect: expect)
    }

    /// The Hosted by page opened (a new budget, a fresh listing) or closed.
    mutating func hostPicker(open: Bool) {
        host.open = open
        host.rounds = 0
        host.since = nil
        host.exhausted = false
        host.wantsListing = false
        if open {
            host.listing = nil
            host.listingNoAnswer = false
        }
    }

    /// Try again: a new budget and one fresh round.
    mutating func hostRetry() {
        host.rounds = 0
        host.since = nil
        host.exhausted = false
        host.listingNoAnswer = false
        // A listing that came back without rows (failed, timed out) is
        // asked again.
        if host.listing?.listing != "ok" { host.listing = nil }
    }

    /// The session closed (round-1 finding 1): an outstanding listing is
    /// withdrawn (its answer, if it comes, is not taken), and nothing read in
    /// that session keeps authority: the readings, the listing in the slot and
    /// the documents still asked go (their answers are still shown, never a
    /// reading). The next session must read again. The settlement fence
    /// stays. A running budget's clock stops until the session is back.
    mutating func hostSessionClosed(now: Int64) {
        host.listingID = nil
        host.listing = nil
        host.listingTakenAskSeq = 0
        host.readings = []
        host.documentAsks = [:]
        if host.since != nil, host.offlineSince == nil { host.offlineSince = now }
    }

    /// A session opened again: the budget's clock resumes where it stopped
    /// (round-1 finding 2, D5: offline time is not spent).
    mutating func hostSessionOpened(now: Int64) {
        if let off = host.offlineSince, let since = host.since { host.since = since + max(0, now - off) }
        host.offlineSince = nil
        // What had no answer was asked through the connection before.
        answersHere = false
        waitAgain(now: now)
    }

    /// One look of the page's loop (plan §10.1 "Refreshing", §10.2): asks
    /// what is missing, after the last receipt, within the budget.
    mutating func hostTick(now: Int64) {
        guard host.open, scope != nil else { return }
        // Another provider in use (the latest document says the host does
        // not apply): nothing to refresh; the page says so.
        if let hosts = state?.hosts, !hosts.applies { return }
        if hostRecovered {
            host.rounds = 0
            host.since = nil
            host.exhausted = false
            return
        }
        if host.exhausted { return }
        let since = host.since ?? now
        host.since = since
        let inFlight = wantsState || host.wantsListing || !asked.isEmpty || host.listingID != nil
        if now - since >= Self.hostBudgetMilliseconds || (!inFlight && host.rounds >= Self.hostRounds) {
            host.exhausted = true
            host.wantsListing = false
            wantsState = false
            return
        }
        guard !inFlight else { return }
        host.rounds += 1
        let authority = hostAuthority
        // (Round-1 finding 3) a listing may show another model than the
        // displayed document: the document is read again too.
        if authority == nil || !hostDisplayAgrees { wantsState = true }
        if !hostLegacy, authority == nil || !hostListingMatches { host.wantsListing = true }
    }

    /// Whether the listing form may be asked now.
    func shouldAskListing(now: Int64) -> Bool {
        guard scope != nil, host.wantsListing, host.listingID == nil, !(host.open && host.exhausted) else { return false }
        if let last = host.lastListingAt, now - last < Self.askSpacingMilliseconds { return false }
        return true
    }

    /// The listing form was handed to the link under `id`.
    mutating func askingListing(_ id: String, now: Int64) {
        host.seq += 1
        host.listingID = id
        host.listingAskSeq = host.seq
        host.listingAskedAt = now
        host.lastListingAt = now
        host.wantsListing = false
        host.listingNoAnswer = false
    }

    /// A `state` arrived: taken as the listing only when it answers the
    /// newest outstanding listing of this chat (never as the document).
    @discardableResult
    mutating func took(listing message: ControlMessage) -> Bool {
        guard scope != nil, let id = message.requestID, let mine = host.listingID, LinkText.same(mine, id),
              let read = RemoteState.read(message), let hosts = read.hosts else { return false }
        host.seq += 1
        host.listingID = nil
        host.listing = hosts
        host.listingTakenAskSeq = host.listingAskSeq
        addReading(listing: true, askSeq: host.listingAskSeq, hosts)
        return true
    }

    var hostPickerReport: HostPickerReport {
        let authority = hostAuthority
        let waiting = hostWaiting
        let spent = host.open && host.exhausted
        let actions = authority != nil && hostDisplayAgrees && !waiting && !spent
        return HostPickerReport(
            open: host.open, listing: host.listing, listingAsking: host.listingID != nil, listingNoAnswer: host.listingNoAnswer,
            authorityModel: authority?.model, authorityBasis: authority?.basis, actionsEnabled: actions,
            rowsEnabled: actions && hostListingMatches && host.listing?.listing == "ok",
            listingMatches: hostListingMatches, legacy: hostLegacy, waiting: waiting, exhausted: spent,
            refreshing: host.open && !spent && state?.hosts?.applies == true && !hostRecovered)
    }
}
