import SwiftUI

// The Settings pages of the real link layer, paired with the assistant on the
// screen (`AppStore.isRemote`): every value is the computer's (`RemoteView`,
// its `state` document), every change is one request (`PhoneCommand` of its
// closed table, or a `RouteChange`), and what came of a press is shown where
// it was pressed. Nothing is shown as known before the computer said it.
// The sample data keeps the prototype's pages (SettingsScreen.swift).

extension PhoneCommand {
    /// The setting a command changes: two presses of one family are the
    /// same switch (the newest one counts).
    var family: String {
        if upgradeFamily { return "upgrade" }
        switch self {
        case .transcribeLocal, .transcribeOpenAI: return "voice"
        case .moreToday: return "more"
        default: return line.flatMap { $0.split(separator: " ").first.map(String.init) } ?? "\(self)"
        }
    }
}

extension RemoteView {
    /// The newest press of a command family.
    func latest(command family: String) -> Press? {
        latest { if case .command(let command) = $0 { return command.family == family } else { return false } }
    }

    /// The value a switch shows: the one asked for while its request is on
    /// its way, the computer's otherwise.
    func shown(_ family: String, computer value: Bool?, asked: (PhoneCommand) -> Bool?) -> Bool? {
        if let press = latest(command: family), press.outcome == .waiting, case .command(let command) = press.ask, let wanted = asked(command) {
            return wanted
        }
        return value
    }
}

/// What came of a press: waiting, done (with the computer's lines), or not
/// done and why.
struct PressNote: View {
    let press: RemoteView.Press
    /// (Host picker) a waiting (`pending`) change that a later reading
    /// shows applied.
    var applied = false
    /// (QA-fix round, Q2) a page's own words for a refusal code, where the
    /// page knows better than the general words what was most likely wrong.
    var refusedText: ((String) -> String?)? = nil
    var retried: ((UUID) -> Void)? = nil
    var retryAllowed = true
    @State private var retryTarget: AssistantTarget?
    @State private var secret = ""
    @Environment(AppStore.self) private var store

    var body: some View {
        note
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
        if press.updating, case .refused("busy", _, _) = press.outcome, let target = store.target {
            Button("Try again") {
                if needsConfirmation { retryTarget = target }
                else { retry(target) }
            }
            .disabled(!retryAllowed)
            .alert(RemoteMapping.title(press.ask) + "?", isPresented: store.askingInChat($retryTarget),
                   presenting: retryTarget) { captured in
                if let prompt = secretPrompt {
                    SecureField(prompt, text: $secret)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Button("Try again", role: secretPrompt == nil ? .destructive : nil) { retry(captured) }
                    .disabled(secretPrompt != nil && secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) { secret = "" }
            }
            .onChange(of: press.id) { _, _ in retryTarget = nil; secret = "" }
            .onDisappear { retryTarget = nil; secret = "" }
        }
    }

    // The press records only that a key or sign-in address was used.
    // Ask for it again, and keep the original revision / route expectation.
    private var secretPrompt: String? {
        guard case .provider(let ask) = press.ask, ask.keyed else { return nil }
        return L(ask.secretIsKey ? "Paste the key" : "Paste the browser's address here")
    }

    private var needsConfirmation: Bool {
        switch press.ask {
        case .command(let command): return command.interrupts
        case .stop: return true
        case .provider(let ask):
            switch ask.kind {
            case .remove, .signIn("logout", _, _), .computerLogin("logout", _): return true
            default: return ask.keyed
            }
        case .route: return false
        }
    }

    private func retry(_ target: AssistantTarget) {
        defer { secret = "" }
        guard retryAllowed, target == store.target else { return }
        let tag: UUID?
        if case .provider(let ask) = press.ask {
            tag = store.provider(ProviderAsk(kind: ask.kind), secret: ask.keyed ? secret : nil, for: target)
        } else {
            tag = store.act(press.ask, for: target)
        }
        if let tag { retried?(tag) }
    }

    /// (Round 1, note) by what came of it, so that a test can tell a done
    /// press from a refused one.
    private var identifier: String {
        switch press.outcome {
        case .waiting, .unsure: return "remote.press.waiting"
        case .done: return "remote.press.ok"
        default: return "remote.press.failed"
        }
    }

    @ViewBuilder private var note: some View {
        let remote = store.remote
        let title = RemoteMapping.title(press.ask, serverName: { id in remote?.servers.first { $0.id == id }?.name },
                                        modelName: { id in remote?.models.first { $0.id == id }?.name })
        switch press.outcome {
        case .waiting:
            NoteRow(tone: .waiting, title: title, detail: L("Waiting for your computer…"))
        case .done(let code, let lines):
            NoteRow(tone: .ok, title: title, detail: doneText(code: code, lines: lines))
        case .refused(let code, let text, let lines):
            if let own = RemoteMapping.refusalText(press.ask, code: code, lines: lines) {
                // (Q3 option A) the app's own words, in place of the computer's.
                NoteRow(tone: .failed, title: title, detail: own)
            } else {
                NoteRow(tone: .failed, title: title, detail: ([refusedText?(code) ?? text] + lines).joined(separator: "\n"))
            }
        case .notKnown:
            NoteRow(tone: .failed, title: title,
                    detail: L("Your computer restarted before it could say whether this was done. It is not done twice; look again in a moment."))
        case .expired:
            NoteRow(tone: .failed, title: title,
                    detail: L("Your computer did not answer in time. It may still have done it: look again in a moment."))
        case .notSent:
            if case .provider(let ask) = press.ask, ask.keyed {
                NoteRow(tone: .failed, title: title,
                        detail: L("Not sent: this phone is not connected to your computer right now, and the key did not leave the phone. Try again when it is."))
            } else {
                NoteRow(tone: .failed, title: title, detail: L("This could not be sent. Try again in a moment."))
            }
        case .noAnswer:
            NoteRow(tone: .failed, title: title, detail: L("Your computer did not answer. Try again."))
        case .unsure:
            NoteRow(tone: .waiting, title: title,
                    detail: L("This phone could not tell yet whether this was saved to be sent. It looks again; do not press again until it says."))
        }
    }

    private func doneText(code: String, lines: [String]?) -> String {
        var parts: [String] = []
        // (Fourth slice) a provider request: its status and what it found.
        if press.reply?.status == "pending" || code == "pending" {
            parts.append(applied ? L("Applied now that the task is done.") : L("It applies when the current task is done."))
        }
        if code == "checked", let models = press.reply?.models {
            parts.append(models.isEmpty ? L("The server answered and lists no model.") : String(format: L("The server answered with %d models."), models.count))
        }
        if code == "saved" { parts.append(L("Signed in. Choose ChatGPT under Provider to use it.")) }
        if let lines, !lines.isEmpty { parts.append(lines.joined(separator: "\n")) } else if parts.isEmpty { parts.append(L("Done.")) }
        return parts.joined(separator: "\n")
    }
}

/// Shown until the computer's document arrived.
struct RemoteReadingRow: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if let omitted = store.remote?.omitted, !omitted.isEmpty {
            // (Round 1, R3) said, never guessed.
            Section {
                Label(String(format: L("Your computer left part of its answer out, because it was too large: %@."), omitted.joined(separator: ", ")),
                      systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(Palette.inkSoft)
            }
        }
        if store.remote?.loaded != true {
            Section {
                ReadingNote(text: String(format: L("Reading %@'s settings from your computer…"), store.current?.name ?? ""))
            }
        }
    }
}

/// That the computer is being read, or, when no answer can come or none came
/// for a while, why the page is empty: never a wheel that turns for good.
struct ReadingNote: View {
    @Environment(AppStore.self) private var store
    let text: String
    @State private var late = false

    var body: some View {
        let row = store.assistantPanel.current
        let why = (row?.state == .unreachable ? AssistantObstacle(in: store)?.endedText : nil)
            ?? row?.state.unread(row?.name ?? "", late: late)
        HStack(spacing: 10) {
            if why == nil { ProgressView() }
            Text(verbatim: why ?? text).font(.footnote).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("remote.reading")
        .task(id: store.target) {
            late = false
            try? await Task.sleep(for: .seconds(20))
            late = !Task.isCancelled
        }
    }
}

/// A switch of the computer: shows its value (or the one on its way) and
/// asks for the command when it is flipped.
struct RemoteToggle: View {
    @Environment(AppStore.self) private var store
    let title: LocalizedStringKey
    let family: String
    let value: Bool?
    let command: (Bool) -> PhoneCommand
    let asked: (PhoneCommand) -> Bool?

    var body: some View {
        let shown = store.remote?.shown(family, computer: value, asked: asked)
        if let shown {
            Toggle(title, isOn: Binding(get: { shown }, set: { store.run(command($0)) }))
                .disabled(store.remote?.waiting({ if case .command(let c) = $0 { return c.family == family } else { return false } }) == true)
        } else {
            // (Round 1, R3) the computer did not say: no switch position is
            // shown as its value.
            LabeledContent(title, value: L("Not known"))
        }
    }
}

extension View {
    /// Reads the computer's state again whenever the page appears, and
    /// (round 1, note) every 15 seconds while it is on the screen: a lost
    /// "settings changed" hint leaves no page stale for long. A reading is a
    /// question: nothing changes on the computer.
    func readsRemote(_ store: AppStore) -> some View {
        task(id: store.isRemote) {
            guard store.isRemote else { return }
            while !Task.isCancelled {
                store.refreshRemote()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }
}

// MARK: - Model

struct RemoteModelSettings: View {
    @Environment(AppStore.self) private var store
    @Binding var path: [SettingsPage]

    var body: some View {
        let remote = store.remote
        let route = remote?.route ?? RemoteState.Route()
        List {
            RemoteReadingRow()
            if let press = remote?.latest({ if case .route = $0 { return true } else { return false } }) {
                Section { PressNote(press: press) }
            }
            if remote?.waitingSettings.isEmpty == false {
                Section {
                    NoteRow(tone: .waiting, title: String(format: L("Waiting for %@ to finish"), store.current?.name ?? ""),
                            detail: (remote?.waitingSettings ?? []).joined(separator: "\n"))
                }
            }
            if remote?.loaded == true {
                // (Fourth slice) providers and servers, each with its page,
                // and "Add a provider".
                RemoteProvidersSection(path: $path)

                // (Settings layout) the model and the effort as two compact
                // menus: a choice asks what its row of the list asked.
                Section {
                    MenuChoiceRow(title: "Model",
                                  value: route.model.map { id in remote?.models.first { $0.id == id }?.name ?? id } ?? L("Not known"),
                                  identifier: "provider.model",
                                  choices: (remote?.models ?? []).map { model in
                                      MenuChoice(id: model.id, title: model.name, selected: route.model == model.id) { store.changeRoute(.model(model.id)) }
                                  },
                                  extraTitle: remote?.otherModelAllowed == true ? L("Another model…") : nil,
                                  extra: { path.append(.anotherModel) })
                    MenuChoiceRow(title: "Thinking effort",
                                  value: route.effort.map { ["low", "medium", "high", "max"].contains($0) ? L($0.capitalized) : $0 } ?? L("Not known"),
                                  identifier: "provider.effort",
                                  choices: ["low", "medium", "high", "max"].map { effort in
                                      MenuChoice(id: effort, title: L(effort.capitalized), selected: route.effort == effort) { store.changeRoute(.effort(effort)) }
                                  })
                    if remote?.hosts != nil { HostedByRow() }
                } header: {
                    // (QA-fix round) a server in use is named by its own name, not "server".
                    Text(String(format: L("With %@"), route.provider == "server"
                                ? (remote?.servers.first { $0.id == route.server }?.name ?? L("your server"))
                                : RemoteMapping.name(ofProvider: route.provider ?? "")))
                } footer: {
                    Text("Higher effort gives more careful answers and takes longer.")
                }
            }
        }
        .navigationTitle("Provider")
        .readsRemote(store)
    }
}

struct RemoteOtherModel: View {
    @Environment(AppStore.self) private var store
    @State private var id = ""
    /// (Round 1, R2) the chat the page was opened in; the typed id is for it.
    @State private var opened: AssistantTarget?

    var body: some View {
        List {
            Section {
                TextField("provider/model-name", text: $id).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Use this model") { store.changeRoute(.model(id.trimmingCharacters(in: .whitespaces)), for: opened) }
                    .disabled(id.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: { Text("Type the model's exact identifier as your provider lists it.") }
            if let press = store.remote?.latest({ if case .route(let change) = $0, case .model = change.change { return true } else { return false } }) {
                Section { PressNote(press: press) }
            }
        }
        .navigationTitle("Another model")
        .readsRemote(store)
        .onAppear { opened = store.target }
        .onChange(of: store.target?.chat) { _, _ in
            id = ""
            opened = store.target
        }
    }
}

/// OpenRouter only (host picker plan §3.1, §8.7, §10): Recommended (the
/// preset company, sent as `default`), Let OpenRouter choose (`automatic`)
/// and every other company that runs the model, from the computer's fresh
/// listing (each sends its slug). A choice is possible only with an
/// authoritative reading (`RemoteDesk.hostAuthority`): the host builds the
/// request from it, never from what this page shows.
struct RemoteHostSettings: View {
    @Environment(AppStore.self) private var store
    /// The chat the page was opened in; a choice is for it alone.
    @State private var opened: AssistantTarget?

    var body: some View {
        let remote = store.remote
        let hosts = remote?.hosts
        let picker = remote?.hostPicker ?? RemoteDesk.HostPickerReport()
        let page = remote.map(RemoteMapping.hostPage) ?? RemoteMapping.HostPage()
        let current = page.current
        let online = store.isRemote
        let actions = online && picker.actionsEnabled
        let choosing = online && picker.rowsEnabled && page.rowsCurrent
        List {
            if !online {
                Section { NoteRow(tone: .waiting, title: L("Connect to your computer to change this.")) }
            } else if picker.exhausted {
                Section {
                    NoteRow(tone: .failed, title: L("Couldn't get a steady reading from your computer, so nothing can be changed right now."))
                    Button(L("Try again")) { store.hostRetry() }.accessibilityIdentifier("hosts.tryAgain")
                }
            } else if hosts != nil, page.updating {
                Section { NoteRow(tone: .waiting, title: L("Updating…")) }
            }
            Section {
                if hosts?.choices.contains("default") == true {
                    ChoiceRow(title: String(format: L("%@ · Recommended"), page.presetRow?.name ?? hosts?.presetHost ?? ""),
                              note: page.presetRow.map { RemoteMapping.hostFigures($0).joined(separator: " · ") } ?? "",
                              selected: current.recommended, enabled: actions) { choose("default") }
                        .accessibilityIdentifier("hosts.recommended")
                        .accessibilityAddTraits(current.recommended ? .isSelected : [])
                }
                if hosts?.choices.contains("automatic") == true {
                    ChoiceRow(title: L("Let OpenRouter choose"), selected: current.automatic, enabled: actions) { choose("automatic") }
                        .accessibilityIdentifier("hosts.automatic")
                        .accessibilityAddTraits(current.automatic ? .isSelected : [])
                }
                if let note = current.note { Text(note).font(.footnote).foregroundStyle(Palette.inkSoft) }
                if let line = current.line { Text(line).font(.footnote).foregroundStyle(Palette.inkSoft).accessibilityIdentifier("hosts.currentLine") }
            }
            if let hosts {
                Section {
                    companies(picker: picker, page: page, choosing: choosing)
                } header: {
                    Text(String(format: L("Companies that run %@"), hosts.model))
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Each model remembers its own choice. Prices are OpenRouter's, per million tokens. If the chosen company stops working, replies fail until you choose again.")
                        if picker.listing?.lanesBypassed == true { Text("While a company is chosen, helpers use the main model.") }
                    }
                }
            }
            if let press = remote?.latest({ if case .route(let change) = $0, case .host = change.change { return true } else { return false } }) {
                Section { PressNote(press: press, applied: remote.map { RemoteMapping.hostPressApplied(press, view: $0) } ?? false) }
            }
        }
        .navigationTitle("Hosted by")
        .readsRemote(store)
        .onAppear {
            opened = store.target
            store.hostPicker(open: true)
        }
        .onDisappear { store.hostPicker(open: false) }
        .onChange(of: store.target?.chat) { _, _ in opened = store.target }
    }

    @ViewBuilder
    private func companies(picker: RemoteDesk.HostPickerReport, page: RemoteMapping.HostPage, choosing: Bool) -> some View {
        if page.legacy {
            Text("Update Briglia on your computer to choose a specific company.").font(.footnote).foregroundStyle(Palette.inkSoft)
                .accessibilityIdentifier("hosts.update")
        } else if page.listFailed {
            Text("Couldn't get the list from OpenRouter.").font(.footnote).foregroundStyle(Palette.inkSoft)
            Button(L("Try again")) { store.hostRetry() }.accessibilityIdentifier("hosts.listTryAgain")
        } else if page.listedForModel {
            if page.rows.isEmpty {
                Text("OpenRouter lists no other companies for this model.").font(.footnote).foregroundStyle(Palette.inkSoft)
            }
            ForEach(page.rows, id: \.slug) { row in
                let selected = page.current.row == row.slug
                ChoiceRow(title: row.name, note: RemoteMapping.hostFigures(row).joined(separator: " · "),
                          selected: selected, enabled: choosing) { choose(RemoteMapping.hostChoiceValue(row)) }
                    .accessibilityIdentifier("hosts.row.\(row.slug)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        } else if page.noAnswer {
            Text("Your computer didn't answer.").font(.footnote).foregroundStyle(Palette.inkSoft)
            Button(L("Try again")) { store.hostRetry() }.accessibilityIdentifier("hosts.listTryAgain")
        } else {
            HStack(spacing: 8) {
                ProgressView()
                Text("Asking OpenRouter…").font(.footnote).foregroundStyle(Palette.inkSoft)
            }
            .accessibilityIdentifier("hosts.asking")
        }
    }

    private func choose(_ value: String) {
        _ = store.changeRoute(.host(value), for: opened ?? store.target)
    }
}

extension ChoiceRow {
    /// A choice that is asked for, not shown as chosen (the computer's
    /// answer says what it came to).
    init(title: String, action: @escaping () -> Void) {
        self.init(title: title, selected: false, action: action)
    }
}

// MARK: - Web

struct RemoteWebSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let remote = store.remote
        let free = remote?.shown("/freesearch", computer: remote?.settings?.freeSearch) {
            if case .freeSearch(let on) = $0 { return on } else { return nil }
        }
        List {
            RemoteReadingRow()
            if remote?.loaded == true {
                ReachNote()
                Section {
                    ChoiceRow(title: L("Free search"), note: L("No key needed. Searches may be kept by the search service."),
                              selected: free == true) { store.run(.freeSearch(true)) }
                    ChoiceRow(title: L("Your Serper key"), note: L("More private. Add the key on your computer."),
                              selected: free == false) { store.run(.freeSearch(false)) }
                } header: { Text("Searching") }

                Section {
                    ForEach(["openrouter", "openai", "opencode"], id: \.self) { backend in
                        ChoiceRow(title: RemoteMapping.name(ofProvider: backend), selected: remote?.webReading == backend) {
                            store.run(.webReading(backend))
                        }
                    }
                    if remote?.webReading == "chatgpt" {
                        ChoiceRow(title: "ChatGPT", note: L("Chosen on your computer."), selected: true) { }
                    }
                } header: { Text("Reading pages") } footer: {
                    Text("Which service reads the pages Briglia opens.")
                }

                Section {
                    RemoteToggle(title: "Web researcher", family: "/websubagent", value: remote?.settings?.webResearcher, command: { .webResearcher($0) }) {
                        if case .webResearcher(let on) = $0 { return on } else { return nil }
                    }
                } footer: { ResearcherFooter() }
            }
            if let press = remote?.latest({ if case .command(let c) = $0 { return ["/freesearch", "/websearch", "/websubagent"].contains(c.family) } else { return false } }) {
                Section { PressNote(press: press) }
            }
        }
        .navigationTitle("Web")
        .readsRemote(store)
    }
}

// MARK: - Helpers

struct RemoteHelperSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let remote = store.remote
        List {
            RemoteReadingRow()
            if remote?.loaded == true {
                Section {
                    RemoteToggle(title: "Use helpers", family: "/subagents", value: remote?.settings?.helpers, command: { .helpers($0) }) {
                        if case .helpers(let on) = $0 { return on } else { return nil }
                    }
                } footer: {
                    Text("Helpers are extra assistants that take on parts of a big task, so the main one stays focused.")
                }
                Section {
                    Button("Show the helper models") { store.run(.helperModels) }
                } footer: { Text("Helper models are chosen on your computer.") }
            }
            if let press = remote?.latest({ if case .command(let c) = $0 { return ["/subagents", "/subagentmodels"].contains(c.family) } else { return false } }) {
                Section { PressNote(press: press) }
            }
        }
        .navigationTitle("Helpers")
        .readsRemote(store)
    }
}

// MARK: - Context (the page `memory`; "Memory" until the settings layout)

struct RemoteMemorySettings: View {
    @Environment(AppStore.self) private var store
    @State private var kept = 10
    /// (Round 1, R2) the chat the page was opened in: "Keep N" asks there or
    /// nowhere, and the count goes back to the computer's when the chat changes.
    @State private var opened: AssistantTarget?

    var body: some View {
        let remote = store.remote
        let status = store.status
        let keep = remote?.settings?.keepSummaries
        List {
            RemoteReadingRow()
            if remote?.loaded == true {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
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
                    RemoteToggle(title: "Tidy up in the background", family: "/prunebackground", value: remote?.settings?.pruneBackground,
                                 command: { .pruneBackground($0) }) { if case .pruneBackground(let on) = $0 { return on } else { return nil } }
                } footer: {
                    Text("Keeps working while the context is tidied. Turn off for models with a small context.")
                }

                Section {
                    if let keep {
                        Toggle("Keep every recent task in detail", isOn: Binding(
                            get: { keep == "all" },
                            set: { store.run(.keepSummaries($0 ? nil : max(1, min(50, kept))), for: opened) }))
                        if keep != "all" {
                            Stepper(value: $kept, in: 1...50) {
                                LabeledContent("Recent tasks kept in detail", value: "\(kept)")
                            }
                            if String(kept) != keep {
                                Button(String(format: L("Keep %d"), kept)) { store.run(.keepSummaries(kept), for: opened) }
                            }
                        }
                    } else {
                        LabeledContent("Recent tasks kept in detail", value: L("Not known"))
                    }
                } footer: {
                    Text("More means recent work is kept in more detail, and the context fills sooner.")
                }

                Section {
                    Button { store.run(.prune) } label: {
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
            if let press = remote?.latest({ if case .command(let c) = $0 { return ["/prunebackground", "/keepsummaries", "/prune"].contains(c.family) } else { return false } }) {
                Section { PressNote(press: press) }
            }
        }
        .navigationTitle("Context")
        .readsRemote(store)
        .onAppear {
            opened = store.target
            kept = Int(store.remote?.settings?.keepSummaries ?? "") ?? 10
        }
        .onChange(of: store.remote?.settings?.keepSummaries) { _, value in kept = Int(value ?? "") ?? kept }
        .onChange(of: store.target?.chat) { _, _ in
            // Another chat: what was chosen here was for the one before.
            opened = store.target
            kept = Int(store.remote?.settings?.keepSummaries ?? "") ?? 10
        }
    }
}

// MARK: - Spending

struct RemoteSpendingSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        List {
            Section {
                Button("Show today's and this month's spending") { store.run(.spend) }
            } footer: {
                Text("Your computer keeps the figures. Limits are set on your computer.")
            }
            if let press = store.remote?.latest(command: "/spend") { Section { PressNote(press: press) } }

            Section {
                HStack(spacing: 10) {
                    ForEach([1, 5, 10], id: \.self) { value in
                        Button { store.run(.moreToday(value)) } label: {
                            Text("+ $\(value)")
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
            if let press = store.remote?.latest(command: "more") { Section { PressNote(press: press) } }
        }
        .navigationTitle("Spending")
        .readsRemote(store)
    }
}

// MARK: - Voice

struct RemoteVoiceSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let remote = store.remote
        let local = remote?.shown("voice", computer: remote?.settings?.voice.map { $0 != "openai" }) {
            if case .transcribeLocal = $0 { return true }
            if case .transcribeOpenAI = $0 { return false }
            return nil
        }
        List {
            RemoteReadingRow()
            if remote?.loaded == true {
                ReachNote()
                Section {
                    ChoiceRow(title: L("On your computer"), note: L("Private and free. A little slower."), selected: local == true) {
                        store.run(.transcribeLocal)
                    }
                    ChoiceRow(title: "OpenAI", note: L("Faster and more accurate. Uses your OpenAI key."), selected: local == false) {
                        store.run(.transcribeOpenAI)
                    }
                } header: { Text("Turning speech into text") }
            }
            if let press = remote?.latest(command: "voice") { Section { PressNote(press: press) } }
        }
        .navigationTitle("Voice notes")
        .readsRemote(store)
    }
}

// MARK: - Notifications

struct RemoteNotificationSettings: View {
    @Environment(AppStore.self) private var store
    @Environment(\.settingsLayout) private var layout

    var body: some View {
        List {
            RemoteReadingRow()
            Section {
                Text("You turn notifications on or off in the iPhone's Settings.").font(.footnote).foregroundStyle(Palette.inkSoft)
                Button("Open iPhone Settings") { SystemSettings.open() }
            }
            if !layout.several { UpdateNoticeSection() }
        }
        .navigationTitle("Notifications")
        .readsRemote(store)
    }
}

// MARK: - Advanced

struct RemoteAdvancedSettings: View {
    @Environment(AppStore.self) private var store
    @Environment(\.settingsLayout) private var layout
    /// The question is about the assistant it was opened for.
    @State private var confirmRestart: AssistantTarget?

    var body: some View {
        let remote = store.remote
        List {
            RemoteReadingRow()
            // (Settings layout) the pages that were on the top level: their
            // own pages read the computer, so they are offered at once.
            if !layout.several { AdvancedLinks() }
            if remote?.loaded == true {
                // (Round 2, RR4; the owner's decision) "Your name" is the
                // computer's: shown, read-only (the CLI's `/setname` only
                // proposes, and its `confirm` names no proposal).
                Section {
                    LabeledContent("Your name", value: remote?.settings?.yourName.map { $0.isEmpty ? L("Not set") : $0 } ?? L("Not known"))
                        .accessibilityIdentifier("settings.yourName")
                } header: { Text("About you") } footer: { Text("What your assistant calls you. To change it, change it on your computer.") }

                Section {
                    RemoteToggle(title: "Wait for archiving before replying", family: "/archiveinline", value: remote?.settings?.archiveInline,
                                 command: { .archiveInline($0) }) { if case .archiveInline(let on) = $0 { return on } else { return nil } }
                    RemoteToggle(title: "GPT models edit files with patches", family: "/gptpatch", value: remote?.settings?.gptPatch,
                                 command: { .gptPatch($0) }) { if case .gptPatch(let on) = $0 { return on } else { return nil } }
                } header: { Text("For experts") } footer: {
                    Text("Leave these as they are unless you were told to change them.")
                }

                Section {
                    Button("Save a memory backup on the computer") { store.run(.exportMind(lite: false)) }
                    Button("Start a new session with the provider") { store.run(.rotateAffinity) }
                    Button(String(format: L("Restart %@"), store.current?.name ?? "")) { confirmRestart = store.target }
                } header: { Text("Maintenance") } footer: {
                    Text("Restoring a backup and deleting all data are done on your computer, so they can't happen by a slip of the thumb.")
                }
            }
            if let press = remote?.latest({ if case .command(let c) = $0 { return ["/archiveinline", "/gptpatch", "/exportmind", "/rotateaffinity", "/restart"].contains(c.family) } else { return false } }) {
                Section { PressNote(press: press) }
            }
        }
        .navigationTitle("Advanced")
        .readsRemote(store)
        .alert(String(format: L("Restart %@?"), store.current?.name ?? ""), isPresented: store.askingInChat($confirmRestart)) {
            Button("Restart", role: .destructive) { store.run(.restart, for: confirmRestart) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(String(format: L("restart.confirm.message"), store.current?.name ?? ""))
        }
    }
}

// MARK: - Connection: the other phones

/// The phones paired with the assistant, from the computer's document. This
/// phone is listed and cannot remove itself here ("Forget" does that); another
/// phone can be removed, with "Remove and erase" as its own explicit choice.
/// Removed at the first assistant, it is removed from the computer's others.
struct RemotePhonesSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.settingsLayout) private var layout
    /// The question: the phone, and the assistant it was opened for.
    @State private var removing: (phone: String, target: AssistantTarget)?
    /// The computer, when it has several assistants.
    private var computer: String? { if case .all(_, let computer)? = layout.reach { return computer } else { return nil } }

    var body: some View {
        if let remote = store.remote, remote.loaded {
            Section {
                ForEach(remote.phones) { phone in
                    HStack(spacing: 10) {
                        Circle().fill(phone.connected ? Palette.ok : Palette.inkFaint).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(phone.thisPhone ? String(format: L("%@ (this phone)"), phone.name) : phone.name).foregroundStyle(Palette.ink)
                            if let at = phone.pairedAt {
                                Text(String(format: L("Paired %@"), at.formatted(date: .abbreviated, time: .omitted)))
                                    .font(.footnote).foregroundStyle(Palette.inkSoft)
                            }
                        }
                        Spacer()
                        if !phone.thisPhone, let target = store.target {
                            Button("Remove…") { removing = (phone.name, target) }.font(.subheadline)
                        }
                    }
                }
                if let press = remote.latest(command: "/unpair") { PressNote(press: press) }
            } header: { Text("Phones") } footer: {
                if let computer {
                    Text(String(format: L("Every phone connected to %@. Removing one removes it from all the assistants. It keeps its chats unless you also erase them."), computer))
                } else {
                    Text("Every phone paired with this assistant. A removed phone keeps its chat unless you also erase it.")
                }
            }
            .alert(String(format: L("Remove %@?"), removing?.phone ?? ""), isPresented: Binding(
                get: { removing.map { store.standsInChat($0.target) } ?? false }, set: { if !$0 { removing = nil } })) {
                Button("Remove", role: .destructive) {
                    if let removing { store.run(.unpair(name: removing.phone, erase: false), for: removing.target) }
                }
                Button(L(computer == nil ? "Remove and erase its chat" : "Remove and erase its chats"), role: .destructive) {
                    if let removing { store.run(.unpair(name: removing.phone, erase: true), for: removing.target) }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                if let computer {
                    Text(String(format: L("That phone can no longer use any assistant on %@. With erase, it also deletes its copy of the chats the next time it is online."), computer))
                } else {
                    Text("That phone stops receiving messages. With erase, it also deletes its copy of the chat the next time it is online.")
                }
            }
        }
    }
}
