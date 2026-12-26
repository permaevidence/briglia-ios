import SwiftUI

/// Status as its own sheet (opened from the activity row in the chat).
struct StatusSheet: View {
    @Environment(\.dismiss) private var dismiss
    var openSettings: (SettingsPage) -> Void
    /// Opens the Stop confirmation straight away (screenshots and review).
    var askToStop = false

    var body: some View {
        NavigationStack {
            StatusContent(openSettings: openSettings, askToStop: askToStop)
                .navigationTitle("Status")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.fontWeight(.semibold).tint(Palette.chestnut)
                    }
                }
        }
    }
}

/// What Telegram's /status answered, as one readable page. Also shown as the
/// first page of Settings, so it is reachable when the assistant is idle.
/// This is the only place with Stop, and Stop asks before it acts.
struct StatusContent: View {
    @Environment(AppStore.self) private var store
    var openSettings: (SettingsPage) -> Void
    var askToStop = false
    /// The question is about the assistant it was opened for.
    @State private var confirmingStop: AssistantTarget?
    @State private var confirmingUpdate: AssistantTarget?

    var body: some View {
        let assistant = store.current
        let status = store.status
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headline(assistant)

                if store.isRemote, store.remote?.loaded != true {
                    Card { ReadingNote(text: String(format: L("Reading %@'s status from your computer…"), assistant?.name ?? "")) }
                }

                if !status.steps.isEmpty {
                    section(isWorking ? "Right now" : "Last task") {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(status.steps) { step in
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(step.time).font(.footnote.monospacedDigit()).foregroundStyle(Palette.inkFaint)
                                    Text(step.label).font(.subheadline)
                                        .foregroundStyle(step.isCurrent ? Palette.ink : Palette.inkSoft)
                                        .fontWeight(step.isCurrent ? .medium : .regular)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }

                if !status.jobs.isEmpty {
                    section("In the background") {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(status.jobs) { job in
                                HStack(alignment: .firstTextBaseline) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(job.title).font(.subheadline).foregroundStyle(Palette.ink)
                                        Text(job.kind).font(.caption).foregroundStyle(Palette.inkSoft)
                                    }
                                    Spacer()
                                    Text(job.running).font(.footnote.monospacedDigit()).foregroundStyle(Palette.inkSoft)
                                }
                            }
                        }
                    }
                }

                if let stopping = store.remote?.stopping, !stopping.isEmpty {
                    section("Still finishing") {
                        Text(stopping.joined(separator: "\n")).font(.subheadline).foregroundStyle(Palette.inkSoft)
                    }
                }

                if let press = store.remote?.latest({ $0 == .stop }) {
                    Card(padding: 0) { List { PressNote(press: press) }.listStyle(.plain).frame(minHeight: 88).scrollDisabled(true) }
                }

                if canStop {
                    Button { confirmingStop = store.target } label: {
                        Label("Stop all work…", systemImage: "stop.circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.stop)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Palette.stop.opacity(0.4), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if store.changeIsWaiting {
                    Card {
                        Label(store.isRemote ? L("A settings change is waiting. It applies when the current task is finished.")
                                : L("A model change is waiting. It applies when the current task is finished."), systemImage: "clock")
                            .font(.footnote)
                            .foregroundStyle(Palette.ink)
                    }
                }

                Card(padding: 0) {
                    VStack(spacing: 0) {
                        Button { openSettings(.memory) } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("Context").font(.subheadline).foregroundStyle(Palette.ink)
                                    Spacer()
                                    Text(status.memoryMeasured ? String(format: L("%d%% used"), Int(status.memoryFraction * 100)) : L("Not measured yet"))
                                        .font(.subheadline).foregroundStyle(Palette.inkSoft)
                                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.inkFaint)
                                }
                                MemoryGauge(status: status)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("status.link.memory")
                        rule
                        // (Settings layout) the page is titled "Provider"; the
                        // row still shows the model in use.
                        link("Provider", value: store.currentModelName, detail: store.currentProvider?.name) { openSettings(.model) }
                        rule
                        if store.isRemote {
                            // The computer's document has no figures: the
                            // Spending page asks for them.
                            link("Spending", value: "") { openSettings(.spending) }
                        } else {
                            link("Spending today", value: money(status.spendToday), detail: String(format: L("%@ this month"), money(status.spendMonth))) { openSettings(.spending) }
                        }
                        rule
                        link("Connection", value: store.computerName, detail: String(format: L("Relays online: %d of %d"), status.relaysOnline, status.relaysTotal)) { openSettings(.connection) }
                    }
                }

                if store.isRemote || store.remote != nil {
                    // Keep the alert owner mounted even if an intervening
                    // status document had to omit the optional block.
                    VStack(spacing: 0) {
                        UpdatePanel()
                        if store.remote?.status?.updates == nil { remoteVersion(assistant) }
                    }
                } else {
                Card {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: L("Briglia %@"), assistant?.version ?? "")).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink)
                            if let update = status.updateAvailable {
                                Text(String(format: L("Version %@ is ready to install."), update)).font(.footnote).foregroundStyle(Palette.inkSoft)
                            } else {
                                Text("Up to date.").font(.footnote).foregroundStyle(Palette.inkSoft)
                            }
                        }
                        Spacer()
                        if status.updateAvailable != nil {
                            Button("Update") { store.perform(.update) }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Palette.chestnut)
                                .padding(.horizontal, 16).frame(minHeight: 36)
                                .overlay(Capsule().strokeBorder(Palette.chestnut.opacity(0.45), lineWidth: 1))
                                .buttonStyle(.plain)
                        }
                    }
                }
                }

                if store.isRemote, let asOf = store.remote?.asOf {
                    Text(String(format: L("As your computer said at %@."), asOf.formatted(date: .omitted, time: .standard)))
                        .font(.caption).foregroundStyle(Palette.inkFaint)
                        .accessibilityIdentifier("status.asof")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Palette.paper)
        .task(id: store.isRemote) {
            // While Status is on the screen it is read again every few
            // seconds (a reading is a question: nothing changes on the
            // computer, and the latest channel does not move).
            guard store.isRemote else { return }
            while !Task.isCancelled {
                store.refreshRemote()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .alert(String(format: L("Update %@?"), store.current?.name ?? ""), isPresented: store.askingInChat($confirmingUpdate)) {
            Button("Update now") { store.run(.upgrade, for: confirmingUpdate) }
            Button("Not now", role: .cancel) { }
        } message: {
            Text(String(format: L("update.confirm.message"), store.current?.name ?? ""))
        }
        .alert(String(format: L("Stop all of %@'s work?"), store.current?.name ?? ""), isPresented: store.askingInChat($confirmingStop)) {
            Button("Stop everything", role: .destructive) { store.stop(confirmingStop) }
            Button("Keep working", role: .cancel) { }
        } message: {
            Text(String(format: L("stop.confirm.message"), store.current?.name ?? ""))
        }
        .onAppear {
            if askToStop { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { confirmingStop = store.target } }
        }
    }

    private func headline(_ assistant: Assistant?) -> some View {
        HStack(alignment: .center, spacing: 14) {
            AssistantPortrait(portrait: store.assistantPanel.current?.portrait, accent: assistant?.accent ?? .chestnut, size: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(title(assistant)).font(.display(.title3)).foregroundStyle(Palette.ink)
                Text(subtitle(assistant)).font(.subheadline).foregroundStyle(Palette.inkSoft)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
    }

    /// Stop is offered only while there is something to stop.
    private var canStop: Bool { isWorking || (halted == nil && !store.status.jobs.isEmpty) }

    /// Off, or it didn't start: what it last did is no longer going on.
    private var halted: (title: String, detail: String)? {
        store.assistantPanel.current.flatMap { $0.state.halted($0.name) }
    }
    private var isWorking: Bool { halted == nil && store.current?.state.isWorking == true }

    private func title(_ assistant: Assistant?) -> String {
        if let halted { return halted.title }
        let name = assistant?.name ?? ""
        switch assistant?.state ?? .idle {
        // (Round 1, R3; round 2, RR3) before the computer said whether it
        // works, nothing is claimed: the name only.
        case .unknown, .connecting: return name
        case .idle: return String(format: L("%@ is ready"), name)
        case .working: return String(format: L("%@ is working"), name)
        case .offline: return String(format: L("%@ is offline"), name)
        case .disconnected: return L("No longer connected")
        }
    }

    private func subtitle(_ assistant: Assistant?) -> String {
        if let halted { return halted.detail }
        if store.isRemote, case .working = assistant?.state ?? .idle {
            // The time is the computer's document's, not the task's start.
            return L("Working on it.")
        }
        switch assistant?.state ?? .idle {
        case .unknown: return L("Not known yet.")
        case .connecting: return L("Connecting…")
        case .idle: return L("Nothing running right now.")
        case .working(_, let since): return String(format: L("On your last message, for %@."), elapsed(since: since))
        case .offline(let since): return String(format: L("Last seen %@ ago."), elapsed(since: since))
        case .disconnected: return ""
        }
    }

    private func money(_ value: Double) -> String { value.formatted(.currency(code: "USD")) }

    /// The computer's version and its update line (`/upgrade status`'s
    /// words, as its document carries them), with the update's controls.
    private func remoteVersion(_ assistant: Assistant?) -> some View {
        let remote = store.remote
        let update = RemoteMapping.updateLine(remote?.update ?? "")
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(format: L("Briglia %@"), remote?.version ?? "")).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink)
                if !update.text.isEmpty {
                    Text(update.text).font(.footnote).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("status.update.line")
                }
                HStack(spacing: 10) {
                    Button("Look for an update") { store.run(.upgradeStatus) }
                    Spacer()
                    // Offered only when the computer knows of an update to install.
                    if update.available {
                        Button("Update…") { confirmingUpdate = store.target }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("status.update.install")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Palette.chestnut)
                .buttonStyle(.plain)
                if let press = remote?.latest(command: "upgrade"), case .command(let command) = press.ask, !command.unifiedUpgrade {
                    List { PressNote(press: press) }.listStyle(.plain).frame(minHeight: 88).scrollDisabled(true)
                }
            }
        }
    }

    private var rule: some View { Rectangle().fill(Palette.line).frame(height: 0.5).padding(.leading, 16) }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Palette.inkSoft).textCase(.uppercase).kerning(0.4)
                content()
            }
        }
    }

    private func link(_ title: LocalizedStringKey, value: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.subheadline).foregroundStyle(Palette.ink)
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 1) {
                    // An empty value takes no line: the detail then sits level
                    // with the title (the live Connection row has no computer name).
                    if !value.isEmpty { Text(value).font(.subheadline).foregroundStyle(Palette.inkSoft).lineLimit(1) }
                    if let detail { Text(detail).font(.caption).foregroundStyle(Palette.inkFaint).lineLimit(1) }
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.inkFaint)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct MemoryGauge: View {
    /// (Round 2, RR3) the gauge's position and its words come from the
    /// snapshot: no position and "not measured yet" until the computer
    /// measured, also for accessibility.
    let status: StatusSnapshot

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.sunken)
                if let fraction = status.gaugeFraction {
                    // (Settings layout, the owner's request) one calm colour
                    // however full: a full context is tidied on its own and
                    // asks nothing of the user (it was the warning colour
                    // above 85%).
                    Capsule().fill(Palette.chestnut)
                        .frame(width: max(8, proxy.size.width * min(1, fraction)))
                }
            }
        }
        .frame(height: 8)
        .accessibilityLabel(Text("Context"))
        .accessibilityValue(Text(status.memoryAccessibilityValue))
    }
}
