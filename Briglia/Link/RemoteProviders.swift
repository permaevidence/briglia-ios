import BrigliaLink
import Foundation

// Providers, keys, servers and Sign in with ChatGPT from the phone (the app's
// fourth slice; the CLI's stages S9a and S9b, plan §3.9). Pure, like
// RemoteDesk.swift.
//
// **Where a key the user types may be on the phone** (the owner's rule: keys
// go straight to the computer's secure store and never appear in chat,
// history, logs or phone files; the phone shows only the last four
// characters):
//
// - the text field while it is typed (view state), emptied by the press that
//   saves it ("Find models" leaves a server's key in its field for Save), by
//   leaving the page and by a change of chat;
// - `PhoneSecret`, a value that cannot be printed or described (it says
//   "•••"), on its way from the press to the host (one closure of the host's
//   queue);
// - the request message the host builds and hands to BrigliaLink, and
//   BrigliaLink's memory of a request that carries a secret
//   (`PhoneLink.pendingRequests`) until the computer answers or the request's
//   lifetime ends; BrigliaLink never writes it to its file (plan §4.7: a
//   secret mutation is unnumbered and never stored);
// - the encrypted gift wrap on the relays (plan §3.9: the computer's design).
//
// Never: the chat's store, the link's file, the request book (`RemoteDesk`
// keeps `ProviderAsk`, which has no field for a secret, only whether one
// travelled and its last four characters), the host's reports, any log.

/// A secret the user typed (an API key, the address a sign-in ended on). It
/// prints as "•••", has no `Equatable`, no `Codable`, and nothing in the app
/// stores it.
struct PhoneSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    fileprivate let text: String

    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_096 else { return nil }
        self.text = trimmed
    }

    var description: String { "•••" }
    var debugDescription: String { "•••" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// The last four characters, only for a key of at least eight (the
    /// computer's own rule for what the phone may see of a key).
    var lastFour: String? { text.count >= 8 ? String(text.suffix(4)) : nil }

    /// Whether the secret appears in a text (a key typed into another field
    /// of the same request would be saved and shown as text: the computer
    /// refuses it, the app does not send it).
    func appears(in other: String) -> Bool { !other.isEmpty && other.contains(text) }

    /// For the request message only (`ProviderAsk.message`).
    fileprivate var json: LinkJSON { .string(text) }
}

/// One request about providers, servers or sign-in, as the phone keeps it:
/// everything but the secret.
struct ProviderAsk: Sendable, Equatable {
    /// A login as the computer's document names it (`state.providers`'
    /// ChatGPT `logins`), for `expect`.
    struct Login: Sendable, Equatable {
        var client: String?
        var generation: Int64
    }

    struct ServerBasis: Sendable, Equatable {
        var address: String
        var revision: String
    }

    enum Kind: Sendable, Equatable {
        /// OpenRouter, OpenCode Go or the OpenAI API: a key (and a model for
        /// the last two). Checked with the provider, saved only if it works;
        /// adding a key never switches to that provider.
        case keyAdd(provider: String, model: String?)
        /// A new key for a provider that has one, against the revision the
        /// screen showed.
        case keyReplace(provider: String, model: String?, revision: String)
        /// "Which models does this address serve?": changes nothing.
        case serverCheck(address: String)
        /// A server of the user's own, new (`server` nil) or edited (with the
        /// address and revision the screen showed).
        case serverSave(server: String?, basis: ServerBasis?, name: String, address: String, model: String, responses: Bool)
        /// A provider or a server removed, against its revision.
        case remove(provider: String?, server: String?, revision: String)
        /// Sign in with ChatGPT: `start`, `status`, `cancel` and `finish` (with
        /// the attempt), `use` and `logout` (with the login).
        case signIn(action: String, attempt: String?, login: Login?)
        /// The older ChatGPT login made on the computer: `use` or `logout`.
        case computerLogin(action: String, generation: Int64)
    }

    var kind: Kind
    /// Whether a secret travelled with it (never the secret).
    var keyed = false
    /// The last four characters of the key that travelled, when it had eight
    /// or more.
    var lastFour: String?

    /// Whether this request must carry a secret, may carry one, or must not.
    enum SecretRule { case required, optional, never }

    var secretRule: SecretRule {
        switch kind {
        case .keyAdd, .keyReplace: return .required
        case .serverCheck, .serverSave: return .optional
        case .signIn(let action, _, _): return action == "finish" ? .required : .never
        case .remove, .computerLogin: return .never
        }
    }

    /// The request, or nil when it cannot be one: a secret missing or not
    /// allowed, a word the computer does not take, a secret that appears in
    /// another field of the request, an empty field. Also checked by
    /// BrigliaLink's closed schema when the message is made.
    func message(id: String, secret: PhoneSecret?) -> ControlMessage? {
        switch secretRule {
        case .required: guard secret != nil else { return nil }
        case .never: guard secret == nil else { return nil }
        case .optional: break
        }
        var members: [LinkJSON.Member] = [.init("id", .string(id))]
        var texts: [String] = []
        func add(_ name: String, _ value: String?) {
            guard let value else { return }
            members.append(.init(name, .string(value)))
            texts.append(value)
        }
        let type: ControlType
        switch kind {
        case .keyAdd(let provider, let model):
            guard ["openrouter", "opencode", "openai"].contains(provider) else { return nil }
            type = .keyAdd
            add("provider", provider)
            if let secret { members.append(.init("key", secret.json)) }
            add("model", model)
        case .keyReplace(let provider, let model, let revision):
            guard ["openrouter", "opencode", "openai"].contains(provider), !revision.isEmpty else { return nil }
            type = .keyReplace
            add("provider", provider)
            if let secret { members.append(.init("key", secret.json)) }
            add("model", model)
            members.append(.init("expect", .object([.init("revision", .string(revision))])))
        case .serverCheck(let address):
            type = .serverCheck
            guard !address.isEmpty else { return nil }
            add("address", address)
            if let secret { members.append(.init("key", secret.json)) }
        case .serverSave(let server, let basis, let name, let address, let model, let responses):
            guard (server == nil) == (basis == nil), !name.isEmpty, !address.isEmpty, !model.isEmpty else { return nil }
            // Responses only with a key (the computer's rule). (Round 1, R6)
            // an edit may leave the key out: the computer uses the key it
            // saved for the unchanged address (`PhoneKeys.saveServer`'s
            // effective key) and refuses it if there is none.
            guard !responses || secret != nil || server != nil else { return nil }
            type = .serverSave
            add("server", server)
            if let basis {
                members.append(.init("expect", .object([.init("address", .string(basis.address)), .init("revision", .string(basis.revision))])))
                texts += [basis.address, basis.revision]
            }
            add("name", name)
            add("address", address)
            if let secret { members.append(.init("key", secret.json)) }
            add("model", model)
            members.append(.init("protocol", .string(responses ? "responses" : "chat")))
        case .remove(let provider, let server, let revision):
            guard (provider == nil) != (server == nil), !revision.isEmpty else { return nil }
            type = .removal
            add("provider", provider)
            add("server", server)
            members.append(.init("expect", .object([.init("revision", .string(revision))])))
        case .signIn(let action, let attempt, let login):
            guard ["start", "finish", "status", "cancel", "use", "logout"].contains(action) else { return nil }
            type = .signIn
            add("action", action)
            if let secret { members.append(.init("address", secret.json)) }
            switch action {
            case "finish", "cancel":
                guard let attempt, !attempt.isEmpty else { return nil }
                members.append(.init("expect", .object([.init("attempt", .string(attempt))])))
            case "use", "logout":
                guard let login, let client = login.client else { return nil }
                members.append(.init("expect", .object([
                    .init("route", .string("official")), .init("client", .string(client)), .init("generation", .integer(login.generation)),
                ])))
            default:
                break
            }
        case .computerLogin(let action, let generation):
            guard action == "use" || action == "logout" else { return nil }
            type = .computerLogin
            add("action", action)
            members.append(.init("expect", .object([.init("route", .string("computer")), .init("generation", .integer(generation))])))
        }
        // A secret typed into another field would be saved and shown as text.
        if let secret, texts.contains(where: { secret.appears(in: $0) }) { return nil }
        return try? ControlMessage(type, members)
    }

    /// (Round 1, R1) whether `message` would build it with this secret: the
    /// one check made before any part of a press is kept.
    func admits(_ secret: PhoneSecret?) -> Bool { message(id: "0", secret: secret) != nil }

    /// (Round 1, R1) whether the secret it carries is an API key (of which
    /// the phone may show four characters). The address a sign-in ended on
    /// is not: nothing of it is kept.
    var secretIsKey: Bool {
        switch kind {
        case .keyAdd, .keyReplace, .serverCheck, .serverSave: return true
        case .remove, .signIn, .computerLogin: return false
        }
    }

    /// Whether the computer answers it once and keeps no record (it changes
    /// nothing): no answer in `RemoteDesk.inquiryMilliseconds` means "no
    /// answer", not "not known".
    var isInquiry: Bool {
        switch kind {
        case .serverCheck: return true
        case .signIn(let action, _, _): return action == "status"
        default: return false
        }
    }
}

/// The computer's `provider_result` beyond ok and code: `applied` or
/// `pending`, and its `state` (the entry as it is now, masked; a sign-in's
/// attempt and address; a server's models), as the app reads them.
struct ProviderReply: Sendable, Equatable {
    var status: String?
    var state: LinkJSON?

    /// A sign-in that waits: its attempt, the address to open in the
    /// browser, when it stops working (seconds), how it ends (`paste`).
    var signIn: (attempt: String, url: String?, expires: Int64?)? {
        guard let state, let attempt = state.member("attempt")?.stringValue else { return nil }
        return (attempt, state.member("url")?.stringValue, state.member("expires_at")?.integerValue)
    }

    /// A server check's models and the protocol that answered.
    var models: [String] { RemoteState.strings(state?.member("models")) }
    var serverProtocol: String? { state?.member("protocol")?.stringValue }
}
