import Foundation

// MARK: - Assistants

enum AssistantState: Equatable {
    case idle
    /// (Round 2, RR3) the computer has not said whether it is working (no
    /// reading yet, or a reading without it): never shown as ready.
    case unknown
    case working(step: String, since: Date)
    case offline(since: Date)
    /// (Media slice, the owner's request of 2026-11-29) the phone is
    /// reconnecting, within its grace period (`ConnectionGrace`): shown as a
    /// quiet "Connecting…", never as offline, and no banner.
    case connecting
    /// The phone is not paired with it any more; its chat is still on the
    /// phone and can be read.
    case disconnected

    var isWorking: Bool { if case .working = self { return true } else { return false } }
    var isOffline: Bool { if case .offline = self { return true } else { return false } }
    var isDisconnected: Bool { self == .disconnected }
}

enum AssistantAccent: String { case chestnut, sage }

struct Assistant: Identifiable, Equatable {
    let id: String
    var name: String
    var computer: String
    var version: String
    var state: AssistantState
    var unread: Int
    var preview: String
    var accent: AssistantAccent
    /// Only on rows published by AppStore, so even a delayed row tap
    /// cannot open a replacement pairing under the same assistant key.
    var chatTarget: AssistantTarget?
    /// Only for a chat that is no longer connected: the picture its assistant
    /// had last. Nil: not known.
    var portrait: AssistantPanel.Portrait?
}

// MARK: - Messages

enum Sender: Equatable { case user, assistant }

/// How far a message sent from this phone has got.
/// `sent`: a relay holds it. `seen`: the computer has it (protocol receipt,
/// shown as one plain tick; it says nothing about anyone reading it).
/// `failed`: it never left the phone (a tap sends it). `refused`: the
/// computer did not take it. `unknown`: what became of it is not known (a
/// tap sends it again). `resent`: a text of an earlier connection that the
/// user sent again later (it is in the chat again, further down).
/// `notSentTooLarge` (fifth slice, round 1, R10): a file the phone could not
/// offer at all (no file host took it and it is too large for the relays):
/// not a refusal of the computer, which never saw it. `notUploaded`: a file
/// whose upload didn't finish, or the text that belongs to it.
enum Delivery: Equatable { case sending, sent, seen, waiting, failed, refused, unknown, resent, notSentTooLarge, notUploaded }

/// Why a pairing code was not taken.
enum PairingProblem: Equatable {
    /// Not a Briglia pairing code.
    case notACode
    /// Its ten minutes are over.
    case expired
    /// It names a relay this version of the app does not connect to.
    case relay
    /// The phone is connected to an assistant already.
    case alreadyPaired
    /// "Remove this computer" is not finished yet for the computer of this
    /// code. The scanner goes on by itself when it is.
    case removing
    /// The phone may have a chat with this computer that it can't open just
    /// now. A second connection beside it is never made.
    case unreadable
    /// It could not be saved on the phone.
    case storage
    /// The user gave the pairing up before the code was looked at (the
    /// screen it was read on was closed): nothing was done, and there is
    /// nothing to say.
    case withdrawn
}

/// What a question on the screen is about ("Delete this chat?", "Forget
/// this assistant?", "Rename", "Stop"): the assistant it was opened for,
/// and, when it is about a pairing, that pairing. Captured when the
/// question is opened; its answer goes to this target or nowhere
/// (`AppStore.stands`), whatever is on the screen by then.
struct AssistantTarget: Equatable {
    let assistant: String
    /// The pairing with that assistant when the question was opened (the
    /// link's name for it); nil when the phone was not connected to it.
    let pairing: String?
    /// (Third slice, round 1, R2) the chat when the question was opened:
    /// the assistant, the pairing and the wipe generation (the link's name
    /// for it). A request to the computer asked through the question goes to
    /// that chat or nowhere; nil when there was none.
    var chat: String? = nil
    /// Opaque, in-process identity of this store's route and composer
    /// generation. Never persist it or send it to the computer.
    var place: String? = nil
}

/// A pairing that is being made: the code was taken, and the computer has
/// not answered yet.
struct PairingWait: Equatable {
    var name: String
    /// When the code stops working.
    var expires: Date
}

/// Why Briglia wrote. Replies have no label; things Briglia started on its
/// own carry a small caption so they are never mistaken for an answer.
enum Origin: Equatable { case reply, reminder, watcher, background, update, notice }

enum SamplePicture: Equatable { case letter, chart }

/// (Fifth slice) a real file of the chat, as the screens show it.
struct FileShown: Equatable {
    enum State: Equatable {
        /// Being fetched (an incoming file) or uploaded (an outgoing one).
        case receiving
        /// On this phone, at this place (the vault's).
        case kept(URL)
        /// It never came: the app's reason (`too_large`, `address`, `corrupt`).
        case unreceived(String)
        /// A file the user sent whose copy is not on this phone (any more).
        case notOnPhone
        /// (Round 1, R10) an incoming file of a chat no longer connected (an
        /// ended pairing, an archive): nothing is receiving it any more.
        case notReceived
        /// (Round 2, RR2) fetched and checked, but it could not be kept on
        /// this phone yet (a write or a flush failed): tried again, not
        /// acknowledged (the computer keeps it owed).
        case notSavedYet
    }

    /// (Round 1, R10) what an incoming file's row shows: its stored reason
    /// when it never came, the vault's copy when it is kept, "Receiving…"
    /// only while the chat is the live one (where its fetch runs), and
    /// "not received" in a chat no longer connected.
    /// (Round 2, RR2) `unsaved`: the host could not keep it durably yet; a
    /// name visible in the vault is then not shown as kept.
    static func incoming(code: String?, kept: URL?, live: Bool, unsaved: Bool = false) -> State {
        if let code, code.hasPrefix("unreceived-") { return .unreceived(String(code.dropFirst("unreceived-".count))) }
        if live, unsaved { return .notSavedYet }
        if let kept { return .kept(kept) }
        return live ? .receiving : .notReceived
    }

    /// (Round 1, R10) an outgoing file's delivery: a file the phone could
    /// not offer (`too_large_for_relays`) is not "refused by the computer".
    /// Nor is one whose upload didn't finish, or its text (`not_uploaded`).
    static func outgoing(_ delivery: Delivery, code: String?) -> Delivery {
        code == "not_uploaded" ? .notUploaded :
        code == "too_large_for_relays" ? .notSentTooLarge : delivery
    }
    var name: String
    var mime: String
    /// `voice`, `photo` or `file`, as the sender said.
    var kind: String?
    var size: Int64?
    var state: State

    var isPhoto: Bool {
        if let kind { return kind == "photo" }
        return ["image/jpeg", "image/png", "image/heic", "image/gif", "image/webp"].contains(mime.lowercased())
    }
    var isVoice: Bool { kind == "voice" }
    /// (Media slice) a video: it travels as a plain file, so its type (or,
    /// without one, its name's extension) says so.
    var isVideo: Bool {
        guard !isPhoto, !isVoice else { return false }
        if mime.lowercased().hasPrefix("video/") { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v"].contains(ext) && !mime.lowercased().hasPrefix("audio/")
    }
}

struct Attachment: Identifiable, Equatable {
    enum Kind: Equatable {
        case photo(SamplePicture)
        case document(name: String, detail: String)
        /// (Fifth slice) a real file of the live link.
        case file(FileShown)
    }
    /// (Media slice) stable for a real file (its message's id): a fresh id
    /// at every reading made each redraw a new view, which forgot its own
    /// state, so a viewer set to open by a tap never did (found by the
    /// laboratory's viewer scene).
    let id: UUID
    var kind: Kind

    init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

struct VoiceNote: Equatable {
    var seconds: Int
    var transcript: String?
}

struct Choice: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var isPrimary: Bool = false
}

struct ChatMessage: Identifiable, Equatable {
    let id: UUID
    var sender: Sender
    var date: Date
    var text: String = ""
    var attachments: [Attachment] = []
    var voice: VoiceNote?
    var choices: [Choice] = []
    var chosen: String?
    var delivery: Delivery = .seen
    var origin: Origin = .reply
    /// Whether a tap can send it again (a text that failed or whose fate
    /// is not known). False for a text of an earlier connection while the
    /// phone is not connected to that assistant.
    var canRetry = true
    /// Stamped on the copy given to a message row. A UUID alone is only
    /// unique within its source and cannot identify a retry or a choice.
    var chatTarget: AssistantTarget?

    init(id: UUID = UUID(), _ sender: Sender, at date: Date, _ text: String = "",
         attachments: [Attachment] = [], voice: VoiceNote? = nil, choices: [Choice] = [],
         delivery: Delivery = .seen, origin: Origin = .reply, canRetry: Bool = true) {
        self.id = id; self.sender = sender; self.date = date; self.text = text
        self.attachments = attachments; self.voice = voice; self.choices = choices
        self.delivery = delivery; self.origin = origin; self.canRetry = canRetry
    }
}

struct Draft {
    var text: String = ""
    var attachments: [Attachment] = []
    var voice: VoiceNote?
}

/// (Fifth slice) a file the user chose (a photo, a document, a recorded
/// voice note), before it is sent.
struct PickedFile: Equatable, Identifiable {
    /// (Media slice) `video`: a video of the library. It travels as a plain
    /// file (BrigliaLink's class `file`, type `video/mp4`): the link has no
    /// class of its own for it.
    enum Kind: String, Equatable { case photo, file, voice, video }
    let id: UUID
    /// The copy sent by default (for a photo or a video: the compressed one,
    /// or the original when compressing does not help; see `MediaPolicy`).
    var data: Data
    var name: String
    var mime: String
    var kind: Kind
    /// "WxH" for a photo, when known.
    var dimensions: String?
    /// (Media slice) the original, sent instead when the message goes with
    /// "Full quality" on. Nil: this file has one copy only, sent whatever
    /// the switch says.
    var fullQuality: FullQualityCopy?
    /// (Build 3) a video's small thumbnail for the composer tray (a JPEG of
    /// its frame, no metadata): the phone's own, never sent.
    var poster: Data? = nil

    init(id: UUID = UUID(), data: Data, name: String, mime: String, kind: Kind, dimensions: String? = nil,
         fullQuality: FullQualityCopy? = nil) {
        self.id = id
        self.data = data
        self.name = name
        self.mime = mime
        self.kind = kind
        self.dimensions = dimensions
        self.fullQuality = fullQuality
    }

    /// The largest file the computer takes (S10: 50 MB), the transport's own
    /// limit (`BlossomClient.maximumFileBytes`, 50,000,000 bytes). (Codex
    /// round 1, R1: this was 50 MiB, 52,428,800 bytes; an original between
    /// the two was offered to "Full quality", then refused by the transport
    /// after the composer had been emptied.)
    static let maximumBytes = 50 * 1_000_000
    /// At most this many files go with one message.
    static let maximumCount = 10
}

/// (Media slice) the original of a photo or a video whose default copy is
/// compressed.
enum FullQualityCopy: Equatable {
    /// The original's bytes (at most 50 MB), its name, type and size in pixels.
    case original(Data, name: String, mime: String, dimensions: String?)
    /// The original is larger than 50 MB (its size in bytes): only the
    /// compressed copy can go.
    case tooLarge(Int)
}

/// A file in the composer, as the composer shows it (its bytes stay below).
struct ComposerFile: Equatable, Identifiable {
    let id: UUID
    var name: String
    var kind: PickedFile.Kind
    var size: Int
    /// (Media slice) the size of the original sent with "Full quality" on
    /// (nil: one copy only), and whether that original is over 50 MB.
    var fullSize: Int? = nil
    var fullTooLarge = false
    /// The name of the original (nil: the same name).
    var fullName: String? = nil
    /// (Build 3) a video's tray thumbnail (`PickedFile.poster`).
    var poster: Data? = nil

    /// What the tray shows for the switch's position.
    func shown(fullQuality: Bool) -> (name: String, size: Int) {
        guard fullQuality, let fullSize else { return (name, size) }
        return (fullName ?? name, fullSize)
    }
    var hasFullQuality: Bool { fullSize != nil || fullTooLarge }
}

extension ComposerFile {
    /// (Media slice) the composer's view of a picked file (the sample data's).
    init(picked file: PickedFile) {
        self.init(id: file.id, name: file.name, kind: file.kind, size: file.data.count)
        poster = file.poster
        switch file.fullQuality {
        case .original(let data, let name, _, _)?:
            fullSize = data.count
            fullName = name
        case .tooLarge?:
            fullTooLarge = true
        case nil:
            break
        }
    }
}

/// What is in the composer and was not sent: the text being typed, the
/// files chosen to go with it, and whether a voice note is being recorded.
struct ComposerState: Equatable {
    var text = ""
    var recording = false
    var files: [ComposerFile] = []
    /// (Media slice) "Full quality" for this message (off by default; the
    /// composer forgets it once the message is sent or emptied).
    var fullQuality = false

    /// Whether the switch is offered: a photo or a video with an original.
    var offersFullQuality: Bool { files.contains(where: \.hasFullQuality) }
    /// Whether, with the switch on, an original is over 50 MB (the screen
    /// asks before sending those compressed).
    var fullQualityTooLarge: Bool { fullQuality && files.contains(where: \.fullTooLarge) }
}

// MARK: - Status

struct StatusStep: Identifiable, Equatable {
    let id = UUID()
    var time: String
    var label: String
    var isCurrent: Bool = false
    var failed: Bool = false
}

struct BackgroundJob: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var kind: String
    var running: String
}

struct StatusSnapshot: Equatable {
    var steps: [StatusStep] = []
    var jobs: [BackgroundJob] = []
    var memoryUsed: Int = 0          // thousands of tokens
    var memoryLimit: Int = 250
    /// (Third slice, round 1, R3) false when the computer's document gave no
    /// figure (before the first model request it writes "—/250k"), or gave
    /// none at all: the screens say "not measured yet", never 0%.
    var memoryMeasured = true
    var spendToday: Double = 0
    var spendMonth: Double = 0
    var updateAvailable: String?
    var toolsUpToDate: Bool = true
    var pendingChanges: [String] = []
    var relaysOnline: Int = 4
    var relaysTotal: Int = 4

    var memoryFraction: Double { memoryLimit == 0 ? 0 : Double(memoryUsed) / Double(memoryLimit) }
    /// (Round 2, RR3) the gauge's position: none until the computer measured.
    var gaugeFraction: Double? { memoryMeasured ? memoryFraction : nil }
    /// What the gauge says to accessibility: a percentage only once measured.
    var memoryAccessibilityValue: String {
        guard let fraction = gaugeFraction else { return L("Not measured yet") }
        return "\(Int(fraction * 100))%"
    }
}

// MARK: - Settings (everything Telegram does with slash commands)

enum Effort: String, CaseIterable, Identifiable { case low, medium, high, max; var id: String { rawValue } }
enum Transcription: String, CaseIterable, Identifiable { case onComputer, openAI; var id: String { rawValue } }

/// The kinds of provider Briglia can use. OpenRouter is first and recommended.
enum ProviderKind: String, CaseIterable, Identifiable {
    case openRouter, chatGPT, openCode, openAI, server
    var id: String { rawValue }
    var needsKey: Bool { self != .chatGPT && self != .server }
}

/// A provider that is already set up on the computer. The key itself never
/// comes back to the phone; `detail` carries only a hint such as its last
/// four characters.
struct ProviderOption: Identifiable, Equatable {
    let id: String
    var kind: ProviderKind
    var name: String
    var detail: String
    /// True for a ChatGPT login made on the computer with the older route.
    /// The app shows it and can use or remove it, but never creates one.
    var setUpOnComputer = false
}

/// What the app sends when the user adds a provider or replaces a key.
struct ProviderRequest {
    var kind: ProviderKind
    var name = ""
    var key = ""
    var address = ""
    var replacing: String?
}

/// The computer's answer after checking a key, a sign-in or a server.
enum ProviderCheck: Equatable {
    case ok(ProviderOption)
    case failed(String)
}

struct ModelOption: Identifiable, Equatable {
    let id: String
    var name: String
    var note: String
}

struct Relay: Identifiable, Equatable {
    let id: String
    var host: String
    var online: Bool
    var latencyMs: Int
}

struct AssistantSettings: Equatable {
    // Model
    var providerID = "openRouter"
    var modelID = "deepseek-v4.1-flash"
    var effort: Effort = .high
    var host = "Together"
    // Web
    var freeSearch = true
    var freePageReading = true
    var webResearcher = true
    // Helpers
    var helpers = true
    var helperModel = "Same as the main model"
    // Memory
    var tidyInBackground = true
    var summariesKept = 10
    /// Every recent task kept in detail (`/keepsummaries all`).
    var keepAllSummaries = false
    var waitForArchiving = false
    // Spending
    var dailyLimit: Double? = 5
    var monthlyLimit: Double?
    // Voice
    var transcription: Transcription = .onComputer
    // Advanced
    var updateNotices = true
    var gptPatch = true
    var userName = "Alex"
    // This phone
    var notifications = true
    var notificationPreviews = true
    var phoneName = L("Alex's iPhone")
}

enum AssistantAction {
    case freeMemory, restart, update, saveBackup, refreshIdentity, raiseLimit(Double)
}

// MARK: - What the computer said (the real link layer only)

/// Status and Settings as the computer reported them (its `state`
/// document), and what came of the presses in Settings and Status. Only the
/// real link layer has one; on sample data it is nil and the screens show
/// the prototype's values. Nothing in it is shown as known before the
/// computer said it (`loaded`).
struct RemoteView: Equatable {
    struct Phone: Identifiable, Equatable {
        /// (Round 1, note) two phones may have the same name; (round 2, note)
        /// and the same pairing second: the document's order tells them
        /// apart (it names no key).
        var id: String { "\(position)|\(name)|\(pairedAt?.timeIntervalSince1970 ?? 0)|\(thisPhone)" }
        var name: String
        var pairedAt: Date?
        var thisPhone: Bool
        var connected: Bool
        var position = 0
    }

    /// The OpenRouter host of the model in use (Settings › Model ›
    /// Advanced), when it applies.
    struct Hosts: Equatable {
        var model: String
        var presetHost: String?
        /// `default` (Briglia's host) and/or `automatic` (OpenRouter's choice).
        var choices: [String]
        var hosts: [String]
        /// (Host picker) the computer's host state (`HostState` raw value).
        var state: String?
        var basis: String?
    }

    /// A press in Settings or Status and what came of it.
    struct Press: Identifiable, Equatable {
        enum Outcome: Equatable {
            case waiting
            /// The computer did it. `lines`: what it wrote (English: the
            /// computer's detail), nil when only the outcome came.
            case done(code: String, lines: [String]?)
            /// The computer did not do it; `text` says why, in the app's words.
            case refused(code: String, text: String, lines: [String])
            /// The computer restarted before it could say; not done twice.
            case notKnown
            /// It never left the phone.
            case notSent
            /// (Round 1, R1) this phone could not tell yet whether it was
            /// saved to be sent; it looks again.
            case unsure
            /// (Fourth slice) a question that changes nothing got no answer.
            case noAnswer
            /// (Fourth slice, round 1, R5) a request this phone stopped
            /// waiting for: the computer may still have done it.
            case expired
        }

        let id: UUID
        let ask: RemoteDesk.Ask
        let at: Date
        var outcome: Outcome
        /// (Round 2, R4) when the computer's answer settled it on this phone.
        var settledAt: Date?
        /// (Fourth slice) a `provider_result`'s status and state.
        var reply: ProviderReply?
        var updating = false
    }

    /// A document arrived. (Round 1, R3) what it said is per section and per
    /// member: `settings` and `status` below are the document's own, nil
    /// when it did not carry them, and each value in them nil when it did
    /// not say it.
    var loaded = false
    var settings: RemoteState.Settings?
    var status: RemoteState.Status?
    /// A reading is on its way.
    var reading = false
    /// When the computer's document arrived.
    var asOf: Date?
    /// (Fourth slice, round 2, R4) when the reading `asOf` is of was asked:
    /// what it says was so no earlier than this.
    var stateAskedAt: Date?
    var working: Bool?
    var steps: [String] = []
    var background: [String] = []
    var stopping: [String] = []
    var waitingSettings: [String] = []
    var memoryLine = ""
    var version = ""
    var update = ""
    var phones: [Phone] = []
    var hosts: Hosts?
    /// (Host picker) the Hosted by page's listing, authority and budget.
    var hostPicker = RemoteDesk.HostPickerReport()
    /// The model ids of the provider in use, and whether another id may be typed.
    var models: [ModelOption] = []
    var otherModelAllowed = false
    var route = RemoteState.Route()
    /// The computer's ways of reading pages (`/websearch`), as it names them.
    var webReading: String?
    var keepAllSummaries = false
    var assistantName: String?
    /// Sections the computer left out because they did not fit.
    var omitted: [String] = []
    var presses: [Press] = []
    /// (Fourth slice) every provider the computer has, set up or not, with
    /// what the phone may see of its key (the last four characters); its
    /// servers; ChatGPT's logins and a sign-in in progress.
    var providerEntries: [RemoteState.Provider] = []
    var servers: [RemoteState.Server] = []
    var serversUnreadable = false
    var chatGPTLogins: [RemoteState.Login] = []
    var signIn: RemoteState.SignIn?

    /// The newest press of a kind, if any.
    func latest(_ matches: (RemoteDesk.Ask) -> Bool) -> Press? {
        presses.last { matches($0.ask) }
    }

    /// Whether a press of that kind is still waiting for the computer.
    func waiting(_ matches: (RemoteDesk.Ask) -> Bool) -> Bool {
        presses.contains { matches($0.ask) && $0.outcome == .waiting }
    }
}
