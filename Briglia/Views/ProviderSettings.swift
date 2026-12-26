import SwiftUI
import Observation

/// State shared by the pages of "Add a provider" and "Provider details".
@Observable
final class ProviderDraft {
    enum Phase: Equatable { case editing, checking, waiting, failed(String) }

    var kind: ProviderKind = .openRouter
    var name = ""
    var key = ""
    var address = ""
    var phase: Phase = .editing
    /// Set when the computer has accepted the new provider.
    var added: ProviderOption?
    /// The provider whose details are open, or whose key is being replaced.
    var detailID: String?
    var replacing: String?

    func start(_ kind: ProviderKind, replacing: String? = nil) {
        self.kind = kind; self.replacing = replacing
        name = ""; key = ""; address = ""; phase = .editing; added = nil
    }
}

extension ProviderKind {
    /// The kinds "Add a provider" offers, in order. Remove a kind here and it
    /// disappears from the app; providers of that kind already set up on the
    /// computer are still listed and can be used or removed.
    static let offered: [ProviderKind] = [.openRouter, .chatGPT, .openCode, .openAI, .server]

    var title: String { SampleData.name(of: self) }

    var blurb: String {
        switch self {
        case .openRouter: return L("One key, many models. You pay for what you use.")
        case .chatGPT: return L("Use your ChatGPT subscription. You sign in with your browser.")
        case .openCode: return L("A monthly plan with several models.")
        case .openAI: return L("Your own OpenAI API key.")
        case .server: return L("A model running on your computer or your network.")
        }
    }

    var symbol: String {
        switch self {
        case .openRouter: return "arrow.triangle.branch"
        case .chatGPT: return "person.badge.key"
        case .openCode: return "chevron.left.forwardslash.chevron.right"
        case .openAI: return "key"
        case .server: return "desktopcomputer"
        }
    }

    /// Where a key comes from, shown above the key field.
    var keyHelp: String {
        switch self {
        case .openRouter: return L("Create a key at openrouter.ai/keys, then paste it here.")
        case .openCode: return L("Copy your key from opencode.ai, then paste it here.")
        case .openAI: return L("Create a key at platform.openai.com, then paste it here.")
        case .chatGPT, .server: return ""
        }
    }

    var site: String {
        switch self {
        case .openRouter: return "openrouter.ai/keys"
        case .openCode: return "opencode.ai"
        case .openAI: return "platform.openai.com"
        case .chatGPT, .server: return ""
        }
    }
}

/// A tinted note inside a list: waiting, failed or succeeded.
struct NoteRow: View {
    enum Tone { case waiting, failed, ok }
    let tone: Tone
    let title: String
    var detail: String = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: tone == .failed ? "exclamationmark.circle.fill" : tone == .ok ? "checkmark.circle.fill" : "clock")
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .listRowBackground(color.opacity(0.12))
    }

    private var color: Color { tone == .failed ? Palette.stop : tone == .ok ? Palette.ok : Palette.warn }
}

// MARK: - A compact choice (Settings layout)

/// One choice of a compact menu: what it is called, and the press it makes.
struct MenuChoice: Identifiable {
    let id: String
    let title: String
    var note: String = ""
    let selected: Bool
    let action: () -> Void
}

/// (Settings layout, 2026-11-30, the owner's request) a choice that was a
/// long list of rows, as one row with a menu: its name, the value in use,
/// and the choices. Each choice is its own button with the action its row
/// had, so a press asks exactly what the row asked (also when it is the
/// value already in use).
struct MenuChoiceRow: View {
    let title: LocalizedStringKey
    let value: String
    let identifier: String
    let choices: [MenuChoice]
    /// A last item below a divider ("Another model…").
    var extraTitle: String? = nil
    var extra: () -> Void = { }

    var body: some View {
        Menu {
            ForEach(choices) { choice in
                Button(action: choice.action) {
                    if choice.selected { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
                    if !choice.note.isEmpty { Text(choice.note) }
                }
            }
            if let extraTitle {
                Divider()
                Button(extraTitle, action: extra)
            }
        } label: {
            HStack(spacing: 8) {
                Text(title).foregroundStyle(Palette.ink)
                Spacer(minLength: 8)
                Text(value).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(Palette.inkFaint)
            }
            .contentShape(Rectangle())
        }
        .disabled(choices.isEmpty && extraTitle == nil)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(Text(value))
    }
}

/// The page that opens "Hosted by" (OpenRouter only).
struct HostedByRow: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        // (Host picker) the current choice, from the ordinary document (no
        // network); on sample data, the sample's.
        let subtitle = store.remote.map { remote in remote.hosts.flatMap(RemoteMapping.hostedBySubtitle) }
            ?? (store.settings.host == "auto" ? L("Chosen by OpenRouter") : String(format: L("%@ · your choice"), store.settings.host))
        NavigationLink(value: SettingsPage.modelAdvanced) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hosted by").foregroundStyle(Palette.ink)
                if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(Palette.inkSoft) }
            }
        }
        .accessibilityIdentifier("provider.hostedBy")
    }
}

// MARK: - Provider (the page `model`: provider, model, effort; "Model" until the settings layout)

struct ModelSettings: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Environment(\.settingsLayout) private var layout
    @Binding var path: [SettingsPage]

    var body: some View {
        @Bindable var store = store
        let assistant = store.current
        List {
            if store.changeIsWaiting {
                Section {
                    NoteRow(tone: .waiting, title: String(format: L("Waiting for %@ to finish"), assistant?.name ?? ""),
                            detail: L("Your change is saved. It applies when the current task is done."))
                }
            }

            Section {
                ForEach(store.providers) { provider in
                    HStack(spacing: 12) {
                        Button { store.use(provider: provider) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: store.settings.providerID == provider.id ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(store.settings.providerID == provider.id ? Palette.chestnut : Palette.inkFaint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(provider.name).foregroundStyle(Palette.ink)
                                    Text(provider.setUpOnComputer ? L("Set up on the computer") : provider.detail)
                                        .font(.footnote).foregroundStyle(Palette.inkSoft)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if !layout.several {
                            Button { draft.detailID = provider.id; path.append(.providerDetail) } label: {
                                Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Palette.inkSoft)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("Manage this provider"))
                        }
                    }
                }
                // (Settings layout) quieter: keys, ChatGPT sign-in and servers
                // are reached from here and from each provider's "…".
                if layout.several {
                    SettingsRow(page: .accounts, title: "Accounts and keys", symbol: "key", value: "")
                } else {
                    AddProviderButton(path: $path)
                }
            } header: { Text("Provider") } footer: {
                Text("The provider is the service that runs the model. Tap one to use it.")
            }

            if !store.providers.isEmpty {
                // (Settings layout) the model and the effort as two compact
                // menus: a choice sets what its row of the list set.
                Section {
                    MenuChoiceRow(title: "Model", value: store.currentModelName, identifier: "provider.model",
                                  choices: store.models.map { model in
                                      MenuChoice(id: model.id, title: model.name, note: model.note, selected: store.settings.modelID == model.id) {
                                          store.settings.modelID = model.id
                                      }
                                  },
                                  extraTitle: L("Another model…"), extra: { path.append(.anotherModel) })
                    MenuChoiceRow(title: "Thinking effort", value: L(store.settings.effort.rawValue.capitalized), identifier: "provider.effort",
                                  choices: Effort.allCases.map { effort in
                                      MenuChoice(id: effort.rawValue, title: L(effort.rawValue.capitalized), selected: store.settings.effort == effort) {
                                          store.settings.effort = effort
                                      }
                                  })
                    if store.currentProvider?.kind == .openRouter { HostedByRow() }
                } header: {
                    Text(String(format: L("With %@"), store.currentProvider?.name ?? ""))
                } footer: {
                    Text("Higher effort gives more careful answers and takes longer.")
                }
            }
        }
        .navigationTitle("Provider")
    }
}

struct OtherModel: View {
    @State private var id = ""
    var body: some View {
        List {
            Section {
                TextField("provider/model-name", text: $id).autocorrectionDisabled().textInputAutocapitalization(.never)
            } footer: { Text("Type the model's exact identifier as your provider lists it.") }
        }
        .navigationTitle("Another model")
    }
}

/// OpenRouter only: which company's machines run the model.
struct ModelAdvancedSettings: View {
    @Environment(AppStore.self) private var store

    /// Sample companies (demo mode only; release builds never show them).
    static let sample: [RemoteState.HostRow] = [
        RemoteState.HostRow(slug: "together", name: "Together", inMicro: 130_000, outMicro: 440_000, cacheMicro: 30_000, uptimeBP: 9_970,
                            context: 131_072, preset: true, speedTPS: 85),
        RemoteState.HostRow(slug: "deepinfra", name: "DeepInfra", inMicro: 100_000, outMicro: 300_000, uptimeBP: 10_000, context: 163_840),
        RemoteState.HostRow(slug: "fireworks", name: "Fireworks", inMicro: 150_000, outMicro: 600_000, uptimeBP: 9_950, context: 131_072, speedTPS: 140),
        RemoteState.HostRow(slug: "novita", name: "Novita", inMicro: 120_000, outMicro: 400_000, uptimeBP: 9_725, context: 131_072, degraded: true),
    ]

    var body: some View {
        let recommended = Self.sample[0]
        List {
            Section {
                ChoiceRow(title: String(format: L("%@ · Recommended"), recommended.name), note: RemoteMapping.hostFigures(recommended).joined(separator: " · "),
                          selected: store.settings.host == "Together") { store.settings.host = "Together" }
                ChoiceRow(title: L("Let OpenRouter choose"), selected: store.settings.host == "auto") { store.settings.host = "auto" }
            }
            Section {
                ForEach(Self.sample.dropFirst(), id: \.slug) { row in
                    ChoiceRow(title: row.name, note: RemoteMapping.hostFigures(row).joined(separator: " · "),
                              selected: store.settings.host == row.name) { store.settings.host = row.name }
                }
            } header: {
                Text(String(format: L("Companies that run %@"), "DeepSeek V4.1 Flash 1214"))
            } footer: {
                Text("Each model remembers its own choice. Prices are OpenRouter's, per million tokens. If the chosen company stops working, replies fail until you choose again.")
            }
        }
        .navigationTitle("Hosted by")
    }
}

// MARK: - One provider: replace the key, sign out, remove

struct ProviderDetail: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]
    /// The question is about the assistant it was opened for.
    @State private var confirmRemove: AssistantTarget?

    var body: some View {
        let provider = store.providers.first { $0.id == draft.detailID }
        let isOnlyOne = store.providers.count <= 1
        List {
            if let provider {
                Section {
                    LabeledContent(provider.kind == .chatGPT ? L("Sign-in") : provider.kind == .server ? L("Address") : L("Key"),
                                   value: provider.kind.needsKey ? "••••••••" + provider.detail.suffix(4) : provider.detail)
                    LabeledContent("In use", value: store.settings.providerID == provider.id ? L("Yes") : L("No"))
                } footer: {
                    if provider.kind.needsKey {
                        Text("Keys are kept on your computer. They are never shown in full, here or anywhere else.")
                    } else if provider.setUpOnComputer {
                        Text("This sign-in was made on the computer. You can use it or remove it here. Signing in again from this app uses the official ChatGPT sign-in.")
                    }
                }

                Section {
                    if provider.kind == .chatGPT {
                        Button("Sign in again") { draft.start(.chatGPT, replacing: provider.id); path.append(.chatGPT) }
                    } else if provider.kind == .server {
                        Button("Change the address or key") { draft.start(.server, replacing: provider.id); path.append(.addServer) }
                    } else {
                        Button("Replace the key") { draft.start(provider.kind, replacing: provider.id); path.append(.addKey) }
                    }
                }

                Section {
                    Button(role: .destructive) { confirmRemove = store.target } label: {
                        Text(provider.kind == .chatGPT ? L("Sign out") : L("Remove this provider"))
                    }
                    .disabled(isOnlyOne)
                } footer: {
                    Text(isOnlyOne ? L("This is the only provider. Add another one before removing it; your assistant needs one to work.")
                         : L("If it is the one in use, your assistant moves to another provider you have set up."))
                }
            }
        }
        .navigationTitle(provider?.name ?? "")
        .alert(String(format: L("Remove %@?"), provider?.name ?? ""), isPresented: store.asking($confirmRemove)) {
            Button("Remove", role: .destructive) {
                if let provider, store.removeProvider(provider.id, of: confirmRemove) { path.removeLast() }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The key or sign-in is deleted from your computer.")
        }
    }
}

// MARK: - Add a provider

struct AddProviderPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]

    var body: some View {
        List {
            Section {
                ForEach(ProviderKind.offered) { kind in
                    Button {
                        draft.start(kind)
                        path.append(kind == .chatGPT ? .chatGPT : kind == .server ? .addServer : .addKey)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: kind.symbol)
                                .font(.body)
                                .foregroundStyle(Palette.chestnut)
                                .frame(width: 38, height: 38)
                                .background(Palette.cream, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(kind.title).font(.body.weight(.medium)).foregroundStyle(Palette.ink)
                                    if kind == .openRouter {
                                        Text("Recommended")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Palette.chestnut)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(Palette.cream, in: Capsule())
                                    }
                                }
                                Text(kind.blurb).font(.footnote).foregroundStyle(Palette.inkSoft)
                                    .fixedSize(horizontal: false, vertical: true)
                                if store.providers.contains(where: { $0.kind == kind }) {
                                    Text("Already added").font(.caption).foregroundStyle(Palette.ok)
                                }
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.inkFaint)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("You can add several and switch between them whenever you like.")
            }
        }
        .navigationTitle("Add a provider")
    }
}

struct AddKeyPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]

    var body: some View {
        @Bindable var draft = draft
        let checking = draft.phase == .checking
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(draft.kind.keyHelp).font(.subheadline).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { } label: {
                        Label(String(format: L("Open %@"), draft.kind.site), systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            }

            Section {
                HStack(spacing: 10) {
                    SecureField("API key", text: $draft.key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(checking)
                    Button("Paste") { draft.key = UIPasteboard.general.string ?? draft.key }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                        .disabled(checking)
                }
            } footer: {
                Text("The key travels encrypted to your computer and is kept there. It is never shown in full again.")
            }

            if case .failed(let reason) = draft.phase {
                Section { NoteRow(tone: .failed, title: L("The key didn't work"), detail: reason) }
            }

            Section {
                Button(action: check) {
                    HStack(spacing: 10) {
                        if checking { ProgressView().tint(Palette.onChestnut) }
                        Text(checking ? L("Your computer is checking the key…") : L("Check and save"))
                    }
                }
                .buttonStyle(PrimaryButtonStyle(color: draft.key.isEmpty ? Palette.inkFaint : Palette.chestnut))
                .disabled(draft.key.isEmpty || checking)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                Text("Nothing is saved unless the key works.")
            }
        }
        .navigationTitle(draft.kind.title)
    }

    private func check() {
        draft.phase = .checking
        let request = ProviderRequest(kind: draft.kind, key: draft.key, replacing: draft.replacing)
        store.addProvider(request) { result in
            switch result {
            case .ok(let option): draft.added = option; draft.phase = .editing; draft.key = ""; path.append(.addModel)
            case .failed(let reason): draft.phase = .failed(reason)
            }
        }
    }
}

/// After the computer accepted the provider: pick a model and start using it.
struct AddModelPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]
    @State private var chosen: String?

    var body: some View {
        let provider = draft.added
        let models = provider.map { store.models(of: $0.kind) } ?? []
        let working = store.current?.state.isWorking == true
        List {
            if let provider {
                Section {
                    NoteRow(tone: .ok, title: String(format: L("%@ is connected"), provider.name), detail: provider.detail)
                }

                Section {
                    ForEach(models) { model in
                        ChoiceRow(title: model.name, note: model.note, selected: (chosen ?? models.first?.id) == model.id) { chosen = model.id }
                    }
                } header: { Text("Choose a model") } footer: {
                    Text("You can change it later in Settings.")
                }

                Section {
                    Button(String(format: L("Use %@ now"), provider.name)) {
                        store.use(provider: provider, modelID: chosen ?? models.first?.id)
                        path = [.model]
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    Button("Keep my current provider") { path = [.model] }
                        .buttonStyle(QuietButtonStyle())
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                } footer: {
                    if working {
                        Text(String(format: L("%@ is busy. The change applies when the current task is done."), store.current?.name ?? ""))
                    }
                }
            }
        }
        .navigationTitle(provider?.name ?? "")
        .navigationBarBackButtonHidden(true)
    }
}

struct ChatGPTPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Environment(\.openURL) private var openURL
    @Binding var path: [SettingsPage]

    var body: some View {
        let waiting = draft.phase == .waiting
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Use the ChatGPT plan you already pay for, with no separate bill.")
                        .font(.subheadline).foregroundStyle(Palette.ink)
                    step(1, "Tap Sign in. Your browser opens.")
                    step(2, "Sign in to ChatGPT and allow Briglia.")
                    step(3, "You come back here on your own.")
                }
                .padding(.vertical, 6)
            }

            if waiting {
                Section {
                    NoteRow(tone: .waiting, title: L("Waiting for you to finish in the browser"),
                            detail: L("The sign-in page works for 5 minutes. Your password never passes through this app or your computer."))
                    Button("Open the browser again") { openURL(store.chatGPTSignInURL()) }
                    Button("Cancel", role: .destructive) { draft.phase = .editing }
                }
            } else {
                if case .failed(let reason) = draft.phase {
                    Section { NoteRow(tone: .failed, title: L("The sign-in didn't finish"), detail: reason) }
                }

                Section {
                    Button("Sign in with ChatGPT", action: signIn)
                        .buttonStyle(PrimaryButtonStyle())
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                } footer: {
                    Text("For personal ChatGPT plans. Some Business workspaces don't allow outside apps; if yours refuses, use another provider.")
                }
            }
        }
        .navigationTitle("ChatGPT")
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)").font(.caption.weight(.bold)).foregroundStyle(Palette.chestnut)
                .frame(width: 22, height: 22).background(Palette.cream, in: Circle())
            Text(text).font(.subheadline).foregroundStyle(Palette.ink)
        }
    }

    private func signIn() {
        draft.phase = .waiting
        openURL(store.chatGPTSignInURL())
        store.finishChatGPTSignIn { result in
            guard draft.phase == .waiting else { return }
            switch result {
            case .ok(let option): draft.added = option; draft.phase = .editing; path.append(.addModel)
            case .failed(let reason): draft.phase = .failed(reason)
            }
        }
    }
}

struct AddServerPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProviderDraft.self) private var draft
    @Binding var path: [SettingsPage]

    var body: some View {
        @Bindable var draft = draft
        let checking = draft.phase == .checking
        List {
            Section {
                LabeledContent("Name") {
                    TextField("Home server", text: $draft.name).multilineTextAlignment(.trailing)
                }
                LabeledContent("Address") {
                    TextField("http://192.168.1.20:11434/v1", text: $draft.address)
                        .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                }
                LabeledContent("Key") {
                    SecureField("Optional", text: $draft.key).multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("For a model you run yourself, for example with Ollama or LM Studio. Your computer, not this phone, must be able to reach the address.")
            }

            if case .failed(let reason) = draft.phase {
                Section { NoteRow(tone: .failed, title: L("The server didn't answer"), detail: reason) }
            }

            Section {
                Button(action: check) {
                    HStack(spacing: 10) {
                        if checking { ProgressView().tint(Palette.onChestnut) }
                        Text(checking ? L("Your computer is checking the server…") : L("Check and save"))
                    }
                }
                .buttonStyle(PrimaryButtonStyle(color: draft.address.isEmpty ? Palette.inkFaint : Palette.chestnut))
                .disabled(draft.address.isEmpty || checking)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
        }
        .navigationTitle(L("Your own server"))
    }

    private func check() {
        draft.phase = .checking
        let request = ProviderRequest(kind: .server, name: draft.name, key: draft.key, address: draft.address, replacing: draft.replacing)
        store.addProvider(request) { result in
            switch result {
            case .ok(let option): draft.added = option; draft.phase = .editing; path.append(.addModel)
            case .failed(let reason): draft.phase = .failed(reason)
            }
        }
    }
}
