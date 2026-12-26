import SwiftUI

// The provider pages of the real link layer, paired (fourth slice; the
// computer's S9a and S9b, plan §3.9). Every value is the computer's (`state`:
// providers, servers, ChatGPT logins, a sign-in in progress); every change is
// one `ProviderAsk`. A key or a sign-in address is typed into a secure field
// of this page (view state), goes to the computer with the press, and the
// field is emptied by the press that sends it; the phone shows only the last
// four characters the computer reports. ChatGPT only through the official
// Sign in with ChatGPT.

extension RemoteView {
    func latestProvider(_ matches: (ProviderAsk.Kind) -> Bool) -> Press? {
        latest { if case .provider(let ask) = $0 { return matches(ask.kind) } else { return false } }
    }

    func entry(_ id: String) -> RemoteState.Provider? { providerEntries.first { $0.id == id } }
}


// MARK: - Providers on the Provider page

struct RemoteProvidersSection: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Environment(\.settingsLayout) private var layout
    @Binding var path: [SettingsPage]

    var body: some View {
        let remote = store.remote
        let route = remote?.route ?? RemoteState.Route()
        Section {
            ForEach(store.providers) { provider in
                HStack(spacing: 12) {
                    ChoiceRow(title: provider.name, note: provider.detail, selected: route.provider == provider.id) {
                        store.changeRoute(.provider(provider.id))
                    }
                    if !layout.several { manage(provider.id) }
                }
            }
            ForEach(remote?.servers ?? [], id: \.id) { server in
                HStack(spacing: 12) {
                    ChoiceRow(title: server.name, note: server.model, selected: route.provider == "server" && route.server == server.id) {
                        store.changeRoute(.server(server.id))
                    }
                    if !layout.several { manage("server:" + server.id) }
                }
            }
            // (Fourth slice, round 1, R7) a list the computer could not read
            // is said, not shown as empty.
            if remote?.serversUnreadable == true { ServersUnreadableNote() }
            // (Settings layout) quieter: keys, ChatGPT sign-in and servers
            // are reached from here and from each provider's "…"; with
            // several assistants, from the computer's own page.
            if layout.several {
                SettingsRow(page: .accounts, title: "Accounts and keys", symbol: "key", value: "")
            } else {
                AddProviderButton(path: $path)
            }
        } header: { Text("Provider") } footer: {
            Text("The provider is the service that runs the model. Tap one to use it.")
        }
    }

    private func manage(_ id: String) -> some View {
        Button { draft.detailID = id; path.append(.providerDetail) } label: {
            Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Palette.inkSoft)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("Manage this provider"))
        .accessibilityIdentifier("providers.manage." + id)
    }
}

struct ServersUnreadableNote: View {
    var body: some View {
        Text("Your computer could not read its list of servers. Look at it on the computer.")
            .font(.footnote).foregroundStyle(Palette.warn)
            .accessibilityIdentifier("providers.serversUnreadable")
    }
}

struct AddProviderButton: View {
    @Binding var path: [SettingsPage]

    var body: some View {
        Button { path.append(.addProvider) } label: {
            Label("Add a provider", systemImage: "plus.circle")
        }
        .accessibilityIdentifier("providers.add")
    }
}

// MARK: - The computer's accounts (several assistants)

/// Every account, key and server of the computer, each with its page. What an
/// assistant uses is chosen on that assistant's Provider page.
struct AccountsSettings: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]

    var body: some View {
        let remote = store.remote
        List {
            if store.isRemote { RemoteReadingRow() }
            if !store.isRemote || remote?.loaded == true {
                ReachNote()
                Section {
                    ForEach(store.providers) { row($0.name, $0.detail, id: $0.id) }
                    ForEach(remote?.servers ?? [], id: \.id) { row($0.name, $0.model, id: "server:" + $0.id) }
                    if remote?.serversUnreadable == true { ServersUnreadableNote() }
                    AddProviderButton(path: $path)
                }
            }
        }
        .navigationTitle("Accounts and keys")
        .readsRemote(store)
    }

    private func row(_ name: String, _ detail: String, id: String) -> some View {
        Button { draft.detailID = id; path.append(.providerDetail) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(Palette.ink)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(Palette.inkSoft) }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Palette.inkFaint)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("providers.manage." + id)
    }
}

// MARK: - Add a provider

struct RemoteAddProviderPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]

    var body: some View {
        let remote = store.remote
        List {
            Section {
                ForEach(ProviderKind.offered) { kind in
                    let id = Self.id(kind)
                    let set = id.map { remote?.entry($0)?.keySet == true } ?? false
                    Button {
                        if set, let id {
                            draft.detailID = id
                            path.append(.providerDetail)
                        } else {
                            draft.start(kind)
                            switch kind {
                            case .chatGPT: path.append(.chatGPT)
                            case .server: path.append(.addServer)
                            default: path.append(.addKey)
                            }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: kind.symbol).foregroundStyle(Palette.chestnut).frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind.title).foregroundStyle(Palette.ink)
                                Text(set ? L("Set up. Tap to manage it.") : kind.blurb).font(.footnote).foregroundStyle(Palette.inkSoft)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("providers.kind." + kind.rawValue)
                }
            } footer: {
                Text("Your computer checks every key before saving it. Keys are kept on your computer and never shown in full.")
            }
        }
        .navigationTitle("Add a provider")
        .readsRemote(store)
    }

    /// The computer's id of a keyed provider kind.
    static func id(_ kind: ProviderKind) -> String? {
        switch kind {
        case .openRouter: return "openrouter"
        case .openCode: return "opencode"
        case .openAI: return "openai"
        case .chatGPT: return "chatgpt"
        case .server: return nil
        }
    }
}

// MARK: - A key: add or replace

struct RemoteKeyPage: View {
    /// (Round 1, R2) the chat the page was opened in: what is typed or
    /// chosen here is asked there or nowhere, and is emptied when the chat
    /// on the screen changes.
    @State private var opened: AssistantTarget?
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    /// The key, while it is typed. Emptied by the press that sends it.
    @State private var key = ""
    @State private var model = ""
    /// (QA-fix round, Q1) the saved key the user already answered "use
    /// now" or "keep" for, and the route change "use now" asked.
    @State private var decided: UUID?
    @State private var switchAsked: UUID?

    var body: some View {
        let id = RemoteAddProviderPage.id(draft.kind) ?? "openrouter"
        let entry = store.remote?.entry(id)
        let replacing = draft.replacing != nil
        let needsModel = id == "opencode" || id == "openai"
        List {
            ReachNote()
            Section {
                SecureField("Paste the key", text: $key)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("key.field")
                if needsModel {
                    TextField("Model", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("key.model")
                }
            } header: { Text(draft.kind.title) } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(draft.kind.keyHelp)
                    // (QA-fix round, Q2) the model is typed exactly.
                    if id == "openai" { Text("Exact model name, e.g. gpt-6-luna") }
                    if id == "opencode" { Text("Exact OpenCode model id, e.g. kimi-k3") }
                }
            }
            if replacing, entry?.keySet == true {
                Section { LabeledContent("Key now", value: RemoteMapping.keyLine(entry?.keySet, entry?.keyLastFour)) }
            }
            Section {
                Button(replacing ? L("Check and replace") : L("Check and save")) {
                    let sent = key
                    key = ""
                    let chosen = model.trimmingCharacters(in: .whitespaces)
                    let ask: ProviderAsk.Kind = replacing
                        ? .keyReplace(provider: id, model: needsModel ? chosen : nil, revision: entry?.revision ?? "")
                        : .keyAdd(provider: id, model: needsModel ? chosen : nil)
                    store.provider(ProviderAsk(kind: ask), secret: sent, for: opened)
                }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (needsModel && model.trimmingCharacters(in: .whitespaces).isEmpty)
                          || (replacing && entry?.revision == nil))
                .accessibilityIdentifier("key.save")
            } footer: {
                Text(replacing ? L("Your computer checks the new key with the provider and keeps the old one if it does not work.")
                     : L("Your computer checks the key with the provider and saves it only if it works. Adding a key does not switch to that provider."))
            }
            if let press = store.remote?.latestProvider({ kind in
                switch kind {
                case .keyAdd(let p, _), .keyReplace(let p, _, _): return p == id
                default: return false
                }
            }) {
                // (Q2) on OpenCode's page a refused request is most likely its model name.
                Section { PressNote(press: press, refusedText: { RemoteMapping.keyRefusalText(provider: id, code: $0) }) }
                // (Q1) a new key saved: use that provider now, or keep the one in use.
                if !replacing, case .provider(let asked) = press.ask, case .keyAdd = asked.kind, case .done = press.outcome,
                   decided != press.id, store.remote?.route.provider != id {
                    Section {
                        Button(String(format: L("Use %@ now"), draft.kind.title)) { choose(.use, after: press.id, provider: id) }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("key.useNow")
                        Button("Keep the current provider") { choose(.keep, after: press.id, provider: id) }
                            .accessibilityIdentifier("key.keep")
                    } footer: {
                        Text(String(format: L("%@ is ready. Use it now, or keep the provider you have."), draft.kind.title))
                    }
                }
            }
            // (Q1) what came of "use now": the computer's answer, as on the Model page.
            if let switchAsked, let routePress = store.remote?.presses.first(where: { $0.id == switchAsked }) {
                Section { PressNote(press: routePress, retried: { self.switchAsked = $0 }) }
            }
        }
        .navigationTitle(replacing ? "Replace the key" : "Add a key")
        .accessibilityIdentifier("key.page")
        .readsRemote(store)
        .onAppear { if opened == nil { opened = store.target } }
        .onChange(of: store.target?.chat) { _, _ in
            key = ""; model = ""
            opened = store.target
        }
        .onDisappear { key = "" }
    }

    /// (Q1) the answer to "use now" / "keep": the route changes
    /// `RemoteMapping.keyNextStep` names, asked as tapping a row asks them.
    private func choose(_ step: RemoteMapping.KeyNextStep, after saved: UUID, provider id: String) {
        decided = saved
        for change in RemoteMapping.keyNextStep(step, provider: id) {
            switchAsked = store.changeRoute(change, for: opened)
        }
    }
}

// MARK: - One provider or server

struct RemoteProviderDetailPage: View {
    /// (Round 1, R2) the chat the page was opened in: what is typed or
    /// chosen here is asked there or nowhere, and is emptied when the chat
    /// on the screen changes.
    @State private var opened: AssistantTarget?
    @Environment(AppStore.self) private var store
    @Environment(\.settingsLayout) private var layout
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]
    /// The question: what is removed or signed out, and the assistant it was asked for.
    @State private var confirming: (ask: ProviderAsk, target: AssistantTarget)?

    var body: some View {
        let id = draft.detailID ?? ""
        let remote = store.remote
        List {
            if id == "chatgpt" { ChatGPTReachNote() } else { ReachNote() }
            if id.hasPrefix("server:"), let server = remote?.servers.first(where: { "server:" + $0.id == id }) {
                serverSections(server)
            } else if id == "chatgpt" {
                chatGPTSections(remote)
            } else if let entry = remote?.entry(id) {
                keyedSections(entry)
            } else {
                RemoteReadingRow()
                if remote?.loaded == true {
                    Section { Text("Your computer no longer has this. Look again.").foregroundStyle(Palette.inkSoft) }
                }
            }
            if let press = remote?.latestProvider({ kind in
                if case .remove = kind { return true }
                if case .signIn(let action, _, _) = kind { return action == "use" || action == "logout" }
                if case .computerLogin = kind { return true }
                return false
            }) {
                Section { PressNote(press: press) }
            }
        }
        .navigationTitle("Provider")
        .readsRemote(store)
        .onAppear { if opened == nil { opened = store.target } }
        .onChange(of: store.target?.chat) { _, _ in
            opened = store.target
        }
        .alert(confirming.map { RemoteMapping.title(.provider($0.ask)) + "?" } ?? "", isPresented: Binding(
            get: { confirming.map { store.standsInChat($0.target) } ?? false }, set: { if !$0 { confirming = nil } })) {
            Button("Yes", role: .destructive) { if let confirming { store.provider(confirming.ask, for: confirming.target) } }
            Button("Cancel", role: .cancel) { }
        } message: {
            if let confirming { Text(RemoteMapping.removalConsequence(confirming.ask.kind, reach: layout.reach)) }
        }
    }

    @ViewBuilder private func keyedSections(_ entry: RemoteState.Provider) -> some View {
        Section {
            LabeledContent("Key", value: RemoteMapping.keyLine(entry.keySet, entry.keyLastFour))
            LabeledContent("In use", value: entry.active ? L("Yes") : L("No"))
            if entry.pending == true {
                Text("A change waits until the current task is done.").font(.footnote).foregroundStyle(Palette.inkSoft)
            }
        } header: { Text(entry.name ?? RemoteMapping.name(ofProvider: entry.id)) } footer: {
            Text("Keys are kept on your computer. They are never shown in full, here or anywhere else.")
        }
        Section {
            if entry.keySet == true {
                Button("Replace the key") {
                    draft.start(kind(entry.id), replacing: entry.id)
                    path.append(.addKey)
                }
            } else {
                Button("Add a key") {
                    draft.start(kind(entry.id))
                    path.append(.addKey)
                }
            }
            if let revision = entry.revision, entry.keySet == true, let target = store.target {
                Button(role: .destructive) {
                    confirming = (ProviderAsk(kind: .remove(provider: entry.id, server: nil, revision: revision)), target)
                } label: { Text("Remove this provider") }
            }
        }
    }

    @ViewBuilder private func serverSections(_ server: RemoteState.Server) -> some View {
        Section {
            LabeledContent("Address", value: server.address)
            LabeledContent("Model", value: server.model)
            LabeledContent("Key", value: RemoteMapping.keyLine(server.keySet, server.keyLastFour))
            LabeledContent("In use", value: server.active ? L("Yes") : L("No"))
        } header: { Text(server.name) }
        Section {
            Button("Change the address, model or key") {
                draft.start(.server, replacing: server.id)
                path.append(.addServer)
            }
            if let target = store.target {
                Button(role: .destructive) {
                    confirming = (ProviderAsk(kind: .remove(provider: nil, server: server.id, revision: server.revision)), target)
                } label: { Text("Remove this server") }
            }
        }
    }

    @ViewBuilder private func chatGPTSections(_ remote: RemoteView?) -> some View {
        Section {
            ForEach(Array((remote?.chatGPTLogins ?? []).enumerated()), id: \.offset) { _, login in
                VStack(alignment: .leading, spacing: 8) {
                    Text(login.route == "official" ? L("Sign in with ChatGPT") : L("Set up on the computer"))
                        .foregroundStyle(Palette.ink)
                    Text(login.selected ? L("In use") : (login.login == "signed_in" ? L("Signed in") : L("Not signed in")))
                        .font(.footnote).foregroundStyle(Palette.inkSoft)
                    HStack(spacing: 16) {
                        if !login.selected, let generation = login.generation {
                            Button("Use it") { store.provider(useOrLogout("use", login, generation), for: opened) }
                        }
                        if !RemoteMapping.mustSwitchBeforeSigningOut(login), let generation = login.generation, let target = store.target {
                            Button(login.route == "official" ? L("Sign out") : L("Sign out on the computer"), role: .destructive) {
                                confirming = (useOrLogout("logout", login, generation), target)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                    if RemoteMapping.mustSwitchBeforeSigningOut(login) {
                        Text(String(format: L("To sign out, first choose another AI for %@."), store.current?.name ?? ""))
                            .font(.footnote).foregroundStyle(Palette.inkSoft)
                    }
                }
                .padding(.vertical, 4)
            }
            Button("Sign in with ChatGPT") { draft.start(.chatGPT); path.append(.chatGPT) }
        } header: { Text("ChatGPT") } footer: {
            Text("ChatGPT is added only through the official Sign in with ChatGPT. A sign-in made on the computer with the older route can be used or signed out here.")
        }
    }

    private func useOrLogout(_ action: String, _ login: RemoteState.Login, _ generation: Int64) -> ProviderAsk {
        login.route == "official"
            ? ProviderAsk(kind: .signIn(action: action, attempt: nil, login: ProviderAsk.Login(client: login.client, generation: generation)))
            : ProviderAsk(kind: .computerLogin(action: action, generation: generation))
    }

    private func kind(_ id: String) -> ProviderKind {
        switch id {
        case "opencode": return .openCode
        case "openai": return .openAI
        default: return .openRouter
        }
    }
}

// MARK: - A server of your own

struct RemoteServerPage: View {
    /// (Round 1, R2) the chat the page was opened in: what is typed or
    /// chosen here is asked there or nowhere.
    @State private var opened: AssistantTarget?
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    /// (Fourth slice, round 1, R3 and R7) the form: loaded once, its edit
    /// basis kept, its answers its own (`ServerForm`).
    @State private var form = ServerForm()
    /// The key, while it is typed: sent with "Find models" (a question that
    /// saves nothing) and with Save; emptied by Save, when the page goes and
    /// when the chat changes.
    @State private var key = ""
    @State private var loaded = false

    var body: some View {
        let servers = store.remote?.servers ?? []
        let presses = store.remote?.presses ?? []
        let checked = form.checkResult(in: presses)
        let vanished = form.vanished(in: servers)
        List {
            ReachNote()
            if form.invalidated {
                Section { Text("This page was opened for another chat. Open it again.").foregroundStyle(Palette.inkSoft) }
            } else if vanished {
                Section { Text("Your computer no longer has this. Look again.").foregroundStyle(Palette.inkSoft) }
            }
            Section {
                TextField("Name", text: $form.name).accessibilityIdentifier("server.name")
                TextField("E.g. http://192.168.1.20:8080/v1", text: $form.address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityIdentifier("server.address")
                SecureField(form.isEdit && servers.first(where: { $0.id == draft.replacing })?.keySet == true
                            ? L("Key (leave empty to keep the saved one)") : L("Key, if the server needs one"), text: $key)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("server.key")
            } footer: {
                Text("A key is only sent to an https address or to one on your own network.")
            }
            Section {
                Button("Find models") {
                    guard let ask = form.checkAsk() else { return }
                    let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    form.checked(store.provider(ask, secret: typed.isEmpty ? nil : typed, for: opened))
                }
                .disabled(form.checkAsk() == nil)
                .accessibilityIdentifier("server.check")
                if let checked { PressNote(press: checked, retried: { form.checked($0) }) }
                ForEach(checked?.reply?.models ?? [], id: \.self) { found in
                    ChoiceRow(title: found, selected: form.model == found) { form.model = found }
                }
                // (QA-fix round) labelled: the chosen model's name in a bare
                // field below the list read as a second copy of the row.
                LabeledContent("Model") {
                    TextField("Model", text: $form.model).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("server.model")
                }
                Toggle("Use the Responses API (needs a key)", isOn: $form.responses)
            } header: { Text("Model") }
            Section {
                Button(form.isEdit ? L("Save the changes") : L("Save the server")) {
                    guard let ask = form.saveAsk(servers: servers) else { return }
                    let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    key = ""
                    form.saved(store.provider(ask, secret: typed.isEmpty ? nil : typed, for: opened))
                }
                .disabled(form.saveAsk(servers: servers) == nil)
                .accessibilityIdentifier("server.save")
                if let saved = form.saveResult(in: presses), case .provider(let ask) = saved.ask {
                    PressNote(press: saved, retried: { form.saved($0) },
                              retryAllowed: form.saveAsk(servers: servers)?.kind == ask.kind)
                }
            } footer: {
                Text("Your computer checks the server before saving it. A new server is not switched to by itself.")
            }
        }
        .navigationTitle(form.isEdit ? "Change the server" : "Your own server")
        .readsRemote(store)
        .onAppear {
            if opened == nil { opened = store.target }
            guard !loaded else { return }
            loaded = true
            // (Round 2, R3) the edit asked for, available or not; a new
            // server only when no edit was asked for.
            form = ServerForm.forPage(requested: draft.replacing, servers: store.remote?.serversUnreadable == true ? nil : servers)
        }
        .onChange(of: store.target?.chat) { _, _ in
            // (R3) everything typed goes, and the page asks nothing more.
            key = ""
            form.invalidate()
        }
        .onDisappear { key = "" }
    }
}

// MARK: - Sign in with ChatGPT

/// Whom ChatGPT's account serves, when the computer has several assistants.
private struct ChatGPTReachNote: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let name = store.current?.name ?? ""
        ReachNote(words: { RemoteMapping.chatGPTSharing($0, assistant: name) })
    }
}

struct RemoteChatGPTPage: View {
    /// (Round 1, R2) the chat the page was opened in: what is typed or
    /// chosen here is asked there or nowhere, and is emptied when the chat
    /// on the screen changes.
    @State private var opened: AssistantTarget?
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    /// The address the browser ended on, while it is pasted. Emptied by the
    /// press that sends it.
    @State private var pasted = ""

    var body: some View {
        let remote = store.remote
        // (Fourth slice, round 1, R4) the computer's document first; an
        // attempt that ended (cancelled, finished, expired, ended elsewhere)
        // is not offered again (`SignInPhase`).
        let phase = SignInPhase.of(remote)
        let attempt: String? = { if case .waiting(let attempt, _) = phase { return attempt } else { return nil } }()
        let url: String? = { if case .waiting(_, let url) = phase { return url } else { return nil } }()
        let accountSaved = RemoteMapping.hasSavedChatGPTAccount(remote?.chatGPTLogins ?? [])
        List {
            ChatGPTReachNote()
            Section {
                Text("Your computer starts the official ChatGPT sign-in. You sign in in the browser, then paste back here the address the browser ends on.")
                    .font(.footnote).foregroundStyle(Palette.inkSoft)
                if case .busy = phase {
                    Text("Your computer is finishing this sign-in.").font(.footnote).foregroundStyle(Palette.inkSoft)
                } else if attempt == nil {
                    Button("Start signing in") { store.provider(ProviderAsk(kind: .signIn(action: "start", attempt: nil, login: nil)), for: opened) }
                        .accessibilityIdentifier("chatgpt.start")
                }
            } footer: {
                if accountSaved {
                    Text("Sign in with the ChatGPT account already saved on your computer. To use a different one, change it in Briglia on the computer.")
                }
            }
            if let attempt {
                Section {
                    if let url, let link = URL(string: url), ["https"].contains(link.scheme?.lowercased() ?? "") {
                        Button("Open the sign-in page") { openURL(link) }.accessibilityIdentifier("chatgpt.open")
                    }
                    SecureField("Paste the browser's address here", text: $pasted)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("chatgpt.paste")
                    Button("Finish signing in") {
                        let sent = pasted
                        pasted = ""
                        store.provider(ProviderAsk(kind: .signIn(action: "finish", attempt: attempt, login: nil)), secret: sent, for: opened)
                    }
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("chatgpt.finish")
                    Button("Cancel the sign-in", role: .destructive) {
                        pasted = ""
                        store.provider(ProviderAsk(kind: .signIn(action: "cancel", attempt: attempt, login: nil)), for: opened)
                    }
                    .accessibilityIdentifier("chatgpt.cancel")
                } header: { Text("Signing in") } footer: {
                    Text("Paste it within about five minutes. The address is sent to your computer only, and not kept on this phone.")
                }
            }
            if let press = SignInPhase.note(remote) {
                Section { PressNote(press: press, refusedText: { RemoteMapping.signInFailure(press.ask, code: $0, accountSaved: accountSaved) }) }
            }
        }
        .navigationTitle("ChatGPT")
        .readsRemote(store)
        .onAppear { if opened == nil { opened = store.target } }
        .onChange(of: store.target?.chat) { _, _ in
            pasted = ""
            opened = store.target
        }
        .onChange(of: attempt) { _, _ in pasted = "" }
        .onDisappear { pasted = "" }
    }
}
