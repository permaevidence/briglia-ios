import SwiftUI

enum SettingsPage: String, Hashable {
    case status, model, modelAdvanced, anotherModel, providerDetail, addProvider, addKey, addModel, chatGPT, addServer
    case web, helpers, memory, spending, voice, notifications, assistants, connection, advanced, about

    /// (Settings layout, 2026-11-30, the owner's request) the pages that
    /// are opened from Advanced: a page opened directly (`-page`, Status's
    /// links from the chat) goes back to Advanced. The cases keep their
    /// names (and `-page` values): `model` is the page titled "Provider",
    /// `memory` the one titled "Context".
    var isUnderAdvanced: Bool {
        switch self {
        case .web, .helpers, .voice, .memory, .spending, .notifications, .connection: return true
        default: return false
        }
    }
}

/// Everything Telegram users set with slash commands, in plain words.
/// Status is the first row, so it is one step away when the assistant is idle.
struct SettingsScreen: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsPage]
    @State private var draft: ProviderDraft
    /// A question is about the assistant it was opened for (`AssistantTarget`).
    @State private var renaming: AssistantTarget?
    @State private var newName = ""
    var onAddAssistant: () -> Void = { }

    /// `initialName` opens a page directly. Besides the page names it accepts
    /// a few review states: addkeyfailed, addkeychecking, chatgptwaiting.
    init(initialName: String? = nil, onAddAssistant: @escaping () -> Void = { }) {
        let draft = ProviderDraft()
        var path: [SettingsPage] = []
        switch initialName ?? "" {
        case "addprovider": path = [.model, .addProvider]
        case "addkey": path = [.model, .addProvider, .addKey]
        case "addkeychecking":
            path = [.model, .addProvider, .addKey]; draft.key = "sk-or-v1-8d41c07e9a2b"; draft.phase = .checking
        case "addkeyfailed":
            path = [.model, .addProvider, .addKey]; draft.key = "sk-or-v1-8d41"
            draft.phase = .failed(String(format: L("provider.fail.key"), "OpenRouter"))
        case "addmodel":
            path = [.model, .addProvider, .addKey, .addModel]
            draft.added = ProviderOption(id: "openRouter", kind: .openRouter, name: "OpenRouter", detail: String(format: L("Key ending in %@"), "9a2b"))
        case "chatgpt": path = [.model, .addProvider, .chatGPT]; draft.kind = .chatGPT
        case "chatgptwaiting": path = [.model, .addProvider, .chatGPT]; draft.kind = .chatGPT; draft.phase = .waiting
        case "addserver": path = [.model, .addProvider, .addServer]; draft.kind = .server
        case "providerdetail": path = [.model, .providerDetail]; draft.detailID = "openRouter"
        // (Settings layout) the pages' shown names, besides their old ones.
        case "provider": path = [.model]
        case "context": path = [.advanced, .memory]
        case let name:
            if let page = SettingsPage(rawValue: name) { path = page.isUnderAdvanced ? [.advanced, page] : [page] }
        }
        _path = State(initialValue: path)
        _draft = State(initialValue: draft)
        self.onAddAssistant = onAddAssistant
    }

    var body: some View {
        let assistant = store.current
        NavigationStack(path: $path) {
            Group {
            if assistant?.state.isDisconnected == true {
                // A chat the phone keeps of an assistant it is no longer
                // connected to: there is nothing to set, only the chat.
                KeptChatSettings(onDone: { dismiss() })
            } else {
            List {
                if store.isRemote { RemoteReadingRow() }
                Section {
                    Button { newName = assistant?.name ?? ""; renaming = store.target } label: {
                        HStack(spacing: 14) {
                            Avatar(accent: assistant?.accent ?? .chestnut, size: 54)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(assistant?.name ?? "").font(.display(.title3)).foregroundStyle(Palette.ink)
                                // The computer's name and version come with Status
                                // (not connected yet on the real link layer).
                                if !(assistant?.computer ?? "").isEmpty {
                                    Text(String(format: L("On %@ · Briglia %@"), assistant?.computer ?? "", assistant?.version ?? ""))
                                        .font(.footnote).foregroundStyle(Palette.inkSoft)
                                }
                            }
                            Spacer()
                            if store.namesAreEditable {
                                Text("Rename").font(.subheadline).foregroundStyle(Palette.chestnut)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    // (Round 2, RR1; the owner's decision) the assistant's
                    // name is the computer's: read-only here.
                    .disabled(!store.namesAreEditable)
                    .accessibilityIdentifier("settings.assistantName")
                    if !store.namesAreEditable {
                        Text("To change the name, change it on your computer.")
                            .font(.footnote).foregroundStyle(Palette.inkSoft)
                            .accessibilityIdentifier("settings.nameOnComputer")
                    }
                    SettingsRow(page: .status, title: "Status", symbol: "waveform.path.ecg", value: stateWord(assistant))
                }

                // (Settings layout, 2026-11-30, the owner's request) the top
                // level is the provider, the assistants and their pairings,
                // and Advanced; Web, Helpers, Voice notes, Context, Spending,
                // Notifications and Connection are on Advanced.
                Section {
                    SettingsRow(page: .model, title: "Provider", symbol: "brain", value: store.currentModelName)
                    SettingsRow(page: .assistants, title: "Assistants", symbol: "person.crop.circle", value: "\(store.assistants.count)")
                }

                Section {
                    SettingsRow(page: .advanced, title: "Advanced", symbol: "wrench.and.screwdriver", value: "")
                    SettingsRow(page: .about, title: "About", symbol: "info.circle", value: "")
                } footer: {
                    Text("Restoring a backup and deleting all data stay on your computer, in briglia menu.")
                }
            }
            .settingsList()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            // (Round 2, note) read again every 15 s while it is on the screen,
            // as the live pages are (a lost hint leaves nothing stale).
            .readsRemote(store)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            }
            }
            .navigationDestination(for: SettingsPage.self) { page in
                Group {
                    if store.isRemote, let remote = remotePage(page) {
                        remote
                    } else {
                    switch page {
                    case .status: StatusContent(openSettings: { path.append($0) }).navigationTitle("Status")
                    case .model: ModelSettings(path: $path)
                    case .modelAdvanced: ModelAdvancedSettings()
                    case .anotherModel: OtherModel()
                    case .providerDetail: ProviderDetail(path: $path)
                    case .addProvider: AddProviderPage(path: $path)
                    case .addKey: AddKeyPage(path: $path)
                    case .addModel: AddModelPage(path: $path)
                    case .chatGPT: ChatGPTPage(path: $path)
                    case .addServer: AddServerPage(path: $path)
                    case .web: WebSettings()
                    case .helpers: HelperSettings()
                    case .memory: MemorySettings()
                    case .spending: SpendingSettings()
                    case .voice: VoiceSettings()
                    case .notifications: NotificationSettings()
                    case .assistants: AssistantsSettings(onAdd: onAddAssistant, onForget: { dismiss() })
                    case .connection: ConnectionSettings()
                    case .advanced: AdvancedSettings()
                    case .about: AboutSettings()
                    }
                    }
                }
                .settingsList()
                .navigationBarTitleDisplayMode(.inline)
            }
            .alert("Rename this assistant", isPresented: store.asking($renaming)) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) { }
                Button("Rename") { if !newName.isEmpty { store.rename(renaming, to: newName) } }
            } message: {
                Text("The new name is used here and on your computer.")
            }
        }
        .tint(Palette.chestnut)
        .environment(draft)
    }

    /// The pages of the real link layer, paired (`RemoteSettings.swift`);
    /// nil: the page is the same on both.
    private func remotePage(_ page: SettingsPage) -> AnyView? {
        switch page {
        case .model: return AnyView(RemoteModelSettings(path: $path))
        case .modelAdvanced: return AnyView(RemoteHostSettings())
        case .anotherModel: return AnyView(RemoteOtherModel())
        case .web: return AnyView(RemoteWebSettings())
        case .helpers: return AnyView(RemoteHelperSettings())
        case .memory: return AnyView(RemoteMemorySettings())
        case .spending: return AnyView(RemoteSpendingSettings())
        case .voice: return AnyView(RemoteVoiceSettings())
        case .notifications: return AnyView(RemoteNotificationSettings())
        case .advanced: return AnyView(RemoteAdvancedSettings())
        // (Fourth slice) providers, keys, servers, sign-in.
        case .providerDetail: return AnyView(RemoteProviderDetailPage(path: $path))
        case .addProvider: return AnyView(RemoteAddProviderPage(path: $path))
        case .addKey: return AnyView(RemoteKeyPage())
        case .addServer: return AnyView(RemoteServerPage())
        case .chatGPT: return AnyView(RemoteChatGPTPage())
        default: return nil
        }
    }

    private func stateWord(_ assistant: Assistant?) -> String {
        switch assistant?.state ?? .idle {
        case .idle: return L("Ready")
        case .unknown: return L("Not known yet")
        case .working: return L("Working")
        case .offline: return L("Computer offline")
        case .connecting: return L("Connecting…")
        case .disconnected: return L("No longer connected")
        }
    }
}

/// One row of Settings that opens a page. (Settings layout) every row has
/// an identifier, `settings.row.<page>`, so a test finds it by its page and
/// not by words that may change.
struct SettingsRow: View {
    let page: SettingsPage
    let title: LocalizedStringKey
    let symbol: String
    let value: String

    var body: some View {
        NavigationLink(value: page) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.body).foregroundStyle(Palette.chestnut).frame(width: 26)
                Text(title).foregroundStyle(Palette.ink)
                Spacer(minLength: 8)
                Text(value).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .accessibilityIdentifier("settings.row." + page.rawValue)
    }
}

/// (Settings layout, 2026-11-30, the owner's request) the pages that were on
/// the top level of Settings and are now opened from Advanced, grouped: what
/// the assistant uses, its context and its cost, and this phone. The same
/// rows on the sample data and the real link layer; each value only as the
/// computer's document said it.
struct AdvancedLinks: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let assistant = store.current
        Section {
            SettingsRow(page: .web, title: "Web", symbol: "globe", value: freeSearch.map { $0 ? L("Free search") : L("Your keys") } ?? "")
            SettingsRow(page: .helpers, title: "Helpers", symbol: "person.2", value: helpers.map { $0 ? L("On") : L("Off") } ?? "")
            SettingsRow(page: .voice, title: "Voice notes", symbol: "waveform", value: voiceLocal.map { $0 ? L("On your computer") : "OpenAI" } ?? "")
        } header: { Text("Tools") }

        Section {
            SettingsRow(page: .memory, title: "Context", symbol: "square.stack.3d.up",
                        value: known && store.status.memoryMeasured ? String(format: L("%d%% used"), Int(store.status.memoryFraction * 100)) : "")
            SettingsRow(page: .spending, title: "Spending", symbol: "creditcard",
                        value: store.isRemote ? "" : String(format: L("%@ today"), store.status.spendToday.formatted(.currency(code: "USD"))))
        } header: { Text("Context and cost") }

        Section {
            SettingsRow(page: .notifications, title: "Notifications", symbol: "bell",
                        value: store.isRemote ? "" : (store.settings.notifications ? L("On") : L("Off")))
            SettingsRow(page: .connection, title: "Connection", symbol: "link", value: assistant?.computer ?? "")
        } header: { Text("This phone") }
    }

    /// Values of the real link layer are shown only once the computer said them.
    private var known: Bool { !store.isRemote || store.remote?.loaded == true }
    /// (Round 1, R3) each value as the computer's document said it (nil: it
    /// did not); the sample data's on sample data.
    private var freeSearch: Bool? { store.isRemote ? store.remote?.settings?.freeSearch : store.settings.freeSearch }
    private var helpers: Bool? { store.isRemote ? store.remote?.settings?.helpers : store.settings.helpers }
    private var voiceLocal: Bool? {
        store.isRemote ? store.remote?.settings?.voice.map { $0 != "openai" } : store.settings.transcription == .onComputer
    }
}

extension View {
    func settingsList() -> some View {
        self.listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Palette.paper)
    }
}

/// A row that shows a checkmark when chosen.
struct ChoiceRow: View {
    let title: String
    var note: String = ""
    let selected: Bool
    var enabled = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(enabled ? Palette.ink : Palette.inkFaint)
                    if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(Palette.inkSoft) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Palette.chestnut) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

// MARK: - Web

struct WebSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        List {
            Section {
                ChoiceRow(title: L("Free search"), note: L("No key needed. Searches may be kept by the search service."),
                          selected: store.settings.freeSearch) { store.settings.freeSearch = true }
                ChoiceRow(title: L("Your Serper key"), note: L("More private. Add the key on your computer."),
                          selected: !store.settings.freeSearch) { store.settings.freeSearch = false }
            } header: { Text("Searching") }

            Section {
                ChoiceRow(title: L("Free reader"), note: L("Works for most pages."),
                          selected: store.settings.freePageReading) { store.settings.freePageReading = true }
                ChoiceRow(title: L("Your Jina key"), note: L("Reads more sites, such as forums."),
                          selected: !store.settings.freePageReading) { store.settings.freePageReading = false }
            } header: { Text("Reading pages") }

            Section {
                Toggle("Web researcher", isOn: $store.settings.webResearcher)
            } footer: {
                Text("A helper for longer research. It keeps what it found, so follow-up questions are faster.")
            }
        }
        .navigationTitle("Web")
    }
}

// MARK: - Helpers

struct HelperSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        List {
            Section {
                Toggle("Use helpers", isOn: $store.settings.helpers)
            } footer: {
                Text("Helpers are extra assistants that take on parts of a big task, so the main one stays focused.")
            }
            if store.settings.helpers {
                Section {
                    LabeledContent("For text", value: store.settings.helperModel)
                    LabeledContent("For images", value: store.settings.helperModel)
                } header: { Text("Helper models") } footer: {
                    Text("A cheaper model for simple helper work can lower the cost.")
                }
            }
        }
        .navigationTitle("Helpers")
    }
}

// MARK: - Context (the page `memory`; "Memory" until the settings layout)

struct MemorySettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        let status = store.status
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        // (Round 3, R3-2) a number only once measured.
                        Text(status.memoryMeasured ? String(format: L("%d%% used"), Int(status.memoryFraction * 100)) : L("Not measured yet"))
                            .font(.display(.title2)).foregroundStyle(Palette.ink)
                        Spacer()
                        if status.memoryMeasured {
                            Text(String(format: L("%dk of %dk"), status.memoryUsed, status.memoryLimit)).font(.footnote).foregroundStyle(Palette.inkSoft)
                        }
                    }
                    MemoryGauge(status: status)
                }
                .padding(.vertical, 6)
            } footer: {
                Text("The context is what your assistant keeps in mind for the current conversation. When it fills up, older work is tidied away on its own: nothing is forgotten, it moves to long-term memory. There is nothing you need to do.")
            }

            Section {
                Toggle("Tidy up in the background", isOn: $store.settings.tidyInBackground)
            } footer: {
                Text("Keeps working while the context is tidied. Turn off for models with a small context.")
            }

            Section {
                Stepper(value: $store.settings.summariesKept, in: 1...50) {
                    LabeledContent("Recent tasks kept in detail", value: "\(store.settings.summariesKept)")
                }
            } footer: {
                Text("More means recent work is kept in more detail, and the context fills sooner.")
            }

            Section {
                Button { store.perform(.freeMemory) } label: {
                    HStack {
                        Text("Tidy up now").foregroundStyle(Palette.ink)
                        Spacer()
                        Image(systemName: "arrow.clockwise").font(.footnote.weight(.semibold)).foregroundStyle(Palette.inkFaint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } footer: {
                Text("Tidies finished work away right now. Rarely needed, since it happens on its own.")
            }
        }
        .navigationTitle("Context")
    }
}

// MARK: - Spending

struct SpendingSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let status = store.status
        let settings = store.settings
        List {
            Section {
                HStack(alignment: .top) {
                    amount("Today", status.spendToday)
                    Spacer()
                    amount("This month", status.spendMonth)
                    Spacer()
                }
                .padding(.vertical, 6)
            }

            Section {
                LabeledContent("Daily limit", value: settings.dailyLimit.map { $0.formatted(.currency(code: "USD")) } ?? L("None"))
                LabeledContent("Monthly limit", value: settings.monthlyLimit.map { $0.formatted(.currency(code: "USD")) } ?? L("None"))
            } header: { Text("Limits") } footer: {
                Text("When a limit is reached, paid work pauses and you are told. Limits are set on your computer.")
            }

            Section {
                HStack(spacing: 10) {
                    ForEach([1.0, 5.0, 10.0], id: \.self) { value in
                        Button { store.perform(.raiseLimit(value)) } label: {
                            Text("+ " + value.formatted(.currency(code: "USD").precision(.fractionLength(0))))
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Palette.cream, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.chestnut)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } header: { Text("Allow more today") } footer: {
                Text("Raises today's limit once, so a paused task can continue.")
            }
        }
        .navigationTitle("Spending")
    }

    private func amount(_ title: LocalizedStringKey, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.footnote).foregroundStyle(Palette.inkSoft)
            Text(value.formatted(.currency(code: "USD"))).font(.display(.title)).foregroundStyle(Palette.ink)
        }
    }
}

// MARK: - Voice

struct VoiceSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        List {
            Section {
                ChoiceRow(title: L("On your computer"), note: L("Private and free. A little slower."),
                          selected: store.settings.transcription == .onComputer) { store.settings.transcription = .onComputer }
                ChoiceRow(title: "OpenAI", note: L("Faster and more accurate. Uses your OpenAI key."),
                          selected: store.settings.transcription == .openAI) { store.settings.transcription = .openAI }
            } header: { Text("Turning speech into text") } footer: {
                Text("Voice notes are sent encrypted to your computer and written out there. You see the text under each note.")
            }
        }
        .navigationTitle("Voice notes")
    }
}

// MARK: - Notifications

struct NotificationSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        List {
            Section {
                Toggle("Notifications", isOn: $store.settings.notifications)
                Toggle("Show the message text", isOn: $store.settings.notificationPreviews)
                    .disabled(!store.settings.notifications)
            } footer: {
                Text("Messages are decrypted on this phone. Apple and our notification service only see that something arrived, never what it says.")
            }
            Section {
                Toggle("Tell me about updates", isOn: $store.settings.updateNotices)
            } footer: {
                Text("One message when a new Briglia version is available. Nothing installs on its own.")
            }
        }
        .navigationTitle("Notifications")
    }
}

// MARK: - Connection

/// The computer, this phone's name, the other phones and the relays.
/// (Settings layout, 2026-11-30, the owner's request) "Forget … on this
/// phone" and "Delete this chat" moved to Assistants, unchanged.
struct ConnectionSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        let assistant = store.current
        List {
            // The computer's name, the pairing's date and this phone's
            // name come with Status (the computer's stage S7): on the real
            // link layer nothing is shown as if it were known.
            if !store.isLive {
            Section {
                LabeledContent("Computer", value: assistant?.computer ?? "")
                LabeledContent("Paired", value: Date().addingTimeInterval(-86_400 * 3).formatted(date: .abbreviated, time: .omitted))
                LabeledContent("This phone's name") {
                    TextField("Name", text: $store.settings.phoneName).multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("Messages travel end-to-end encrypted. Only this phone and your computer can read them.")
            }
            }

            if store.isRemote { RemotePhonesSection() }

            Section {
                ForEach(store.relays) { relay in
                    HStack(spacing: 10) {
                        Circle().fill(relay.online ? Palette.ok : Palette.inkFaint).frame(width: 8, height: 8)
                        Text(relay.host).foregroundStyle(Palette.ink)
                        Spacer()
                        // How long a relay takes is not measured on the real
                        // link layer: no number is shown as if it were.
                        Text(relay.online ? (store.isLive ? "" : String(format: L("%d ms"), relay.latencyMs)) : L("Offline"))
                            .font(.footnote.monospacedDigit()).foregroundStyle(Palette.inkSoft)
                    }
                }
                if !store.isLive { Button("Add your own relay") { } }
            } header: { Text("Relays") } footer: {
                Text(RemoteMapping.relaysFooter(count: store.relays.count))
                    .accessibilityIdentifier("connection.relays.footer")
            }

        }
        .navigationTitle("Connection")
    }
}

/// "Delete this chat": the user can always delete the phone's copy of a
/// chat, connected or not. It is a row in Settings, behind a question,
/// never a control on the chat itself.
struct DeleteChatSection: View {
    @Environment(AppStore.self) private var store
    /// The question, and the assistant it is opened for.
    @Binding var confirm: AssistantTarget?

    var body: some View {
        Section {
            Button(role: .destructive) { confirm = store.target } label: { Text("Delete this chat") }
                .accessibilityIdentifier("connection.delete")
        } footer: {
            Text(String(format: L("Deletes this phone's copy of the chat with %@. Nothing is deleted on your computer."), store.current?.name ?? ""))
        }
    }
}

/// Settings of a chat the phone keeps of an assistant it is no longer
/// connected to: its name, that it is not connected, and "Delete this chat".
struct KeptChatSettings: View {
    @Environment(AppStore.self) private var store
    /// The question is about the chat it was opened for. This view shows
    /// whatever kept chat is on the screen: when the assistant it showed
    /// goes (the computer erased it) the next one takes its place in the
    /// same view, and a question that was open must not become that
    /// one's.
    @State private var confirmDelete: AssistantTarget?
    var onDone: () -> Void

    var body: some View {
        let assistant = store.current
        List {
            Section {
                HStack(spacing: 14) {
                    Avatar(accent: assistant?.accent ?? .chestnut, size: 54)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(assistant?.name ?? "").font(.display(.title3)).foregroundStyle(Palette.ink)
                        Text("No longer connected").font(.footnote).foregroundStyle(Palette.inkSoft)
                    }
                }
                .padding(.vertical, 4)
            } footer: {
                Text("To use it again, scan a new code on your computer.")
            }
            DeleteChatSection(confirm: $confirmDelete)
        }
        .settingsList()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { onDone() }.fontWeight(.semibold)
            }
        }
        .alert("Delete this chat?", isPresented: store.asking($confirmDelete)) {
            Button("Delete", role: .destructive) { if store.deleteChat(confirmDelete) { onDone() } }
            Button("Cancel", role: .cancel) { }
        }
    }
}

extension AppStore {
    /// Whether a question is on the screen: only while it stands (the
    /// assistant it was opened for is still the one on the screen). A
    /// question that no longer stands closes by itself.
    func asking(_ question: Binding<AssistantTarget?>) -> Binding<Bool> {
        Binding(get: { self.stands(question.wrappedValue) }, set: { if !$0 { question.wrappedValue = nil } })
    }

    /// (Third slice, round 1, R2) a question that asks the computer for
    /// something stands only while the chat it was opened in (pairing and
    /// wipe generation) is the chat on the screen: a wipe or a new pairing
    /// closes it, and its answer asks nothing.
    func askingInChat(_ question: Binding<AssistantTarget?>) -> Binding<Bool> {
        Binding(get: { self.standsInChat(question.wrappedValue) }, set: { if !$0 { question.wrappedValue = nil } })
    }
}

// MARK: - Advanced

struct AdvancedSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        List {
            // (Settings layout) the pages that were on the top level.
            AdvancedLinks()

            Section {
                LabeledContent("Your name") {
                    TextField("Name", text: $store.settings.userName).multilineTextAlignment(.trailing)
                }
            } header: { Text("About you") } footer: { Text("What your assistant calls you.") }

            Section {
                Toggle("Wait for archiving before replying", isOn: $store.settings.waitForArchiving)
                Toggle("GPT models edit files with patches", isOn: $store.settings.gptPatch)
            } header: { Text("For experts") } footer: {
                Text("Leave these as they are unless you were told to change them.")
            }

            Section {
                Button("Save a memory backup on the computer") { store.perform(.saveBackup) }
                Button("Start a new session with the provider") { store.perform(.refreshIdentity) }
                Button(String(format: L("Restart %@"), store.current?.name ?? "")) { store.perform(.restart) }
            } header: { Text("Maintenance") } footer: {
                Text("Restoring a backup and deleting all data are done on your computer, so they can't happen by a slip of the thumb.")
            }
        }
        .navigationTitle("Advanced")
    }
}

// MARK: - About

struct AboutSettings: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image("MascotFull").resizable().scaledToFit().frame(height: 120)
                    Text("Briglia").font(.display(.title2)).foregroundStyle(Palette.ink)
                    Text("Version 0.1.0 (1)").font(.footnote).foregroundStyle(Palette.inkSoft)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
            }
            Section {
                LabeledContent("Made by", value: "Perma Evidence SA")
                Button("Privacy") { }
                Button("Licences") { }
                Button("briglia.dev") { }
            } footer: {
                Text("This app talks only to your own Briglia. No account, no tracking.")
            }
        }
        .navigationTitle("About")
    }
}

// MARK: - Assistants

/// The assistants this phone keeps, and their pairings: switch to one, pair
/// another, and, for the assistant on the screen (the one with the
/// checkmark), "Forget … on this phone" and "Delete this chat".
/// (Settings layout, 2026-11-30, the owner's request) those two moved here
/// from Connection unchanged: the same rows (and identifiers), the same
/// conditions, the same questions with their Cancel, the same answers (a
/// question is about the assistant on the screen when it was opened, as
/// before: `AppStore.stands`).
struct AssistantsSettings: View {
    @Environment(AppStore.self) private var store
    /// Each question is about the assistant (and, for "forget", the
    /// pairing) it was opened for: its answer goes there or nowhere, and
    /// it is closed when that assistant is no longer the one on the screen.
    @State private var confirmForget: AssistantTarget?
    @State private var confirmDelete: AssistantTarget?
    var onAdd: () -> Void
    var onForget: () -> Void

    var body: some View {
        let assistant = store.current
        let canPairAnother = !(store.isLive && store.hasConnection)
        List {
            Section {
                ForEach(store.assistants) { assistant in
                    Button { store.select(assistant) } label: {
                        HStack(spacing: 12) {
                            Avatar(accent: assistant.accent, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(assistant.name).foregroundStyle(Palette.ink)
                                if assistant.state.isDisconnected {
                                    Text("No longer connected").font(.footnote).foregroundStyle(Palette.inkSoft)
                                } else if !assistant.computer.isEmpty {
                                    Text(String(format: L("On %@ · Briglia %@"), assistant.computer, assistant.version))
                                        .font(.footnote).foregroundStyle(Palette.inkSoft)
                                }
                            }
                            Spacer()
                            if assistant.id == store.currentID {
                                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Palette.chestnut)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                // On the real link layer the phone is connected to one
                // assistant at a time for now: another one is added after
                // the first was forgotten.
                if canPairAnother {
                    Button(action: onAdd) { Label("Pair another assistant", systemImage: "qrcode.viewfinder") }
                        .accessibilityIdentifier("assistants.pair")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if canPairAnother {
                        Text("Each assistant is paired on its own, with the code its computer shows. They don't see each other's chats.")
                    } else {
                        Text("This phone is connected to one assistant at a time for now. To pair another one, forget this one first.")
                    }
                    if store.assistants.count > 1 {
                        Text("Tap an assistant to switch to it. The rows below are for the one with the checkmark.")
                    }
                }
            }

            Section {
                Button(role: .destructive) { confirmForget = store.target } label: {
                    Text(String(format: L("Forget %@ on this phone"), assistant?.name ?? ""))
                }
                .accessibilityIdentifier("connection.forget")
            } header: {
                Text(assistant?.name ?? "")
            } footer: {
                // What "forget" does to the chat is one decision, taken in
                // one place (`Retention.forgetErasesChat`); these words
                // follow it, in the sample data as on the real link layer.
                if !Retention.forgetErasesChat {
                    Text(String(format: L("Disconnects this phone from %@. The chat stays on this phone until you delete it. Your assistant and its memory stay on your computer."), assistant?.name ?? ""))
                } else {
                    Text("Removes the pairing and this phone's copy of the chat. Your assistant and its memory stay on your computer.")
                }
            }

            if store.isLive { DeleteChatSection(confirm: $confirmDelete) }
        }
        .navigationTitle("Assistants")
        .alert("Forget this assistant?", isPresented: store.asking($confirmForget)) {
            Button("Forget", role: .destructive) { if store.forget(confirmForget) { onForget() } }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("To use it again, scan a new code on your computer.")
        }
        .alert("Delete this chat?", isPresented: store.asking($confirmDelete)) {
            Button("Delete", role: .destructive) { if store.deleteChat(confirmDelete) { onForget() } }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Messages that are still being sent will still reach your computer.")
        }
    }
}
