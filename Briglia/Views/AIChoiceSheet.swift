import BrigliaLink
import SwiftUI

@MainActor
struct AIChoiceSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: AIChoiceDraft
    @State private var working = false
    @State private var readFailed = false

    private let name: String
    private let portrait: AssistantPanel.Portrait?
    private let accent: AssistantAccent
    private let accounts: () -> Void
    private let returnChoice: ((AICreationChoice) -> Void)?
    private let formContext: (() -> AIChoiceContext?)?

    init(chat page: AIChatPresentation, accounts: @escaping () -> Void) {
        _draft = State(initialValue: AIChoiceDraft(context: page.context, request: page.request))
        name = page.name
        portrait = page.portrait
        accent = page.accent
        self.accounts = accounts
        returnChoice = nil
        formContext = nil
    }

    /// Pass AIChoiceContext.creation with the form's captured main and
    /// reading. Accounts navigation also belongs to the form's computer.
    init(creating context: AIChoiceContext, latest: @escaping () -> AIChoiceContext?, name: String, portrait: AssistantPanel.Portrait,
         accounts: @escaping () -> Void, onChoose: @escaping (AICreationChoice) -> Void) {
        _draft = State(initialValue: AIChoiceDraft(context: context))
        self.name = name.isEmpty ? L("New assistant") : name
        self.portrait = portrait
        accent = .chestnut
        self.accounts = accounts
        returnChoice = onChoose
        formContext = latest
    }

    private var report: AssistantDesk.Report? { draft.context.reading(in: store) }

    private var waiting: Bool { draft.context.waiting(in: store) }

    private var latest: AIChoiceContext? {
        if let formContext { return formContext() }
        return AIChoiceEntry(store: store)?.context
    }

    /// An open choice moves to the newest list by itself. It is sent only
    /// by a tap on what is shown then.
    private func renew() {
        guard !draft.locked, draft.context.current(in: store) == nil, let latest,
              latest.current(in: store) != nil, latest.follows(draft.context) else { return }
        draft = draft.renewed(on: latest)
    }

    private var status: AIChoiceRequest.Status? {
        guard let report else {
            guard waiting else { return .stale }
            return draft.request == nil ? draft.rejection : .unconfirmed
        }
        if let rejection = draft.rejection { return rejection }
        if draft.submitting { return .sending }
        if let request = draft.request { return request.status(in: report) }
        if let pending = draft.context.pendingStatus(in: report) { return pending }
        if draft.context.current(in: store) == nil { return waiting ? nil : .stale }
        if draft.context.outstanding(in: report) != nil { return .stale }
        return nil
    }

    private var query: AIChoiceDraft.Lookup? {
        guard draft.visible, draft.hosts == .loading, status == nil,
              draft.context.current(in: store) != nil else { return nil }
        return draft.lookup
    }

    var body: some View {
        let ticket = query
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                heading
                if let status {
                    outcome(status)
                } else {
                    editor
                }
                if readFailed {
                    Text("Your computer didn't answer.").font(.footnote).foregroundStyle(Palette.stop)
                }
                Button("Accounts and keys") {
                    guard draft.visible, report != nil else { return }
                    accounts()
                }
                .buttonStyle(QuietButtonStyle())
                .disabled(report == nil || draft.submitting)
                .accessibilityIdentifier("ai.accounts")
            }
            .padding(.horizontal, 16)
            .padding(.top, 30)
            .padding(.bottom, 12)
        }
        .background(Palette.paper)
        .foregroundStyle(Palette.ink)
        .tint(Palette.chestnut)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(478), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Palette.paper)
        .onAppear { draft.visible = scenePhase == .active }
        .onDisappear { draft.visible = false }
        .onChange(of: scenePhase) { _, phase in draft.visible = phase == .active }
        .onChange(of: report) { _, reading in draft.observe(reading) }
        .onChange(of: latest, initial: true) { _, _ in renew() }
        .task(id: ticket?.id) { [draft] in
            guard let ticket else { return }
            if draft.custom || draft.repeated {
                do { try await Task.sleep(for: .milliseconds(draft.repeated ? 1_000 : 350)) } catch { return }
            }
            await draft.ask(ticket, in: store)
            guard draft.hosts == .loading else { return }
            // Also handle a coalesced or missing report without accepting
            // the listing that was already present when we asked.
            do { try await Task.sleep(for: .milliseconds(RemoteDesk.inquiryMilliseconds + 2_000)) }
            catch { return }
            draft.timeout(ticket)
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            AssistantPortrait(portrait: portrait, accent: accent, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: L("AI for %@"), name)).font(.display(.title2))
                    .accessibilityAddTraits(.isHeader)
                Text(String(format: L("Only for %@. Each assistant has its own."), name))
                    .font(.footnote).foregroundStyle(Palette.inkSoft)
            }
        }
        .padding(.horizontal, 6)
    }

    @ViewBuilder private var editor: some View {
        if draft.context.snapshot.providers.isEmpty {
            Text("Set up a provider in Accounts and keys.").font(.callout)
        } else {
            AIChoiceFields(draft: draft)
            if draft.model != nil {
                Text("Higher effort gives more careful answers and takes longer.")
                    .font(.footnote).foregroundStyle(Palette.inkSoft)
                    .padding(.horizontal, 16)
            }
            if report?.refreshing == true {
                Text("Loading…").font(.footnote).foregroundStyle(Palette.inkSoft)
            } else if waiting || report?.pending != nil || report?.enrolling != nil {
                Text("Waiting for your computer…").font(.footnote).foregroundStyle(Palette.inkSoft)
            }
            if draft.changed {
                Text("The AI settings changed. Review the current choices.").font(.footnote).foregroundStyle(Palette.stop)
            }
            if returnChoice == nil, let previous = draft.context.snapshot.change,
               previous.status == .failed || previous.status == .stale {
                Text(AIChoiceRequest.Status(previous.status).message(name))
                    .font(.footnote).foregroundStyle(Palette.stop)
            }
            applyButton
        }
    }

    private var applyButton: some View {
        let editor = draft
        let ticket = editor.lookup
        let displayed = editor.candidate(in: store)
        return Button {
            guard let displayed, draft === editor, editor.lookup == ticket,
                  editor.visible, scenePhase == .active else { return }
            if let returnChoice {
                guard let choice = editor.chooseForCreation(displayed, in: store) else { return }
                returnChoice(choice)
                dismiss()
            } else {
                Task {
                    guard editor.lookup == ticket else { return }
                    await editor.apply(displayed, in: store)
                }
            }
        } label: {
            Text(returnChoice == nil ? L("Apply") : L("Use this choice"))
        }
        .buttonStyle(PrimaryButtonStyle())
        .clipShape(Capsule())
        .disabled(displayed == nil)
        .opacity(displayed == nil ? 0.5 : 1)
        .accessibilityIdentifier("ai.apply")
    }

    @ViewBuilder private func outcome(_ status: AIChoiceRequest.Status) -> some View {
        let reading = report
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(status.message(name)).font(.headline)
                if let selection = draft.request?.choice.selection ?? waitingSelection {
                    Text(AIChoiceLabel(selection, in: draft.context.snapshot).title)
                        .font(.subheadline).foregroundStyle(Palette.inkSoft)
                }
                if let picker = reading?.picker, let active = picker.active,
                   let label = AIChoiceLabel(picker.providers.first { $0.id == active }) {
                    Text(String(format: L("In use now · %@"), label.title)).font(.footnote).foregroundStyle(Palette.inkSoft)
                } else if reading?.refreshing == true {
                    ProgressView("Updating…")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A waiting change is looked at again by itself (`AIChoiceRefresh`).
        if status != .applied, status != .pending, !draft.submitting, let reading {
            reviewActions(reading)
        }
        Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle()).clipShape(Capsule())
    }

    private var waitingSelection: PickerSelection? {
        guard draft.context.creationRevision == nil, let change = draft.context.snapshot.change,
              change.status == .pending else { return nil }
        return change.selection
    }

    @ViewBuilder private func reviewActions(_ reading: AssistantDesk.Report) -> some View {
        if returnChoice == nil, let entry = AIChoiceEntry(store: store), let fresh = entry.context,
           fresh.source == draft.context.source, fresh.access.owner == draft.context.access.owner,
           fresh.snapshot.context.target == draft.context.snapshot.context.target,
           fresh.snapshot.context.computer == draft.context.snapshot.context.computer {
            if let request = draft.request, reading.pending == request.operation, reading.retryable,
               entry.request?.operation == request.operation {
                Button("Try again") { send(.retry(operationID: request.operation.operationID), from: fresh) }
                    .buttonStyle(QuietButtonStyle()).disabled(working)
            } else if draft.rejection != nil || fresh.access != draft.context.access, fresh.snapshot.change?.status != .pending,
               reading.pending == nil, reading.deferred == nil {
                Button("Review current choices") {
                    guard draft.visible, fresh.current(in: store) != nil else { return }
                    draft.visible = false
                    draft = AIChoiceDraft(context: fresh)
                    draft.visible = true
                    readFailed = false
                }
                .buttonStyle(QuietButtonStyle())
            } else if reading.pending == nil {
                Button("Refresh") { send(.refresh, from: fresh) }
                    .buttonStyle(QuietButtonStyle()).disabled(working)
            }
        } else if reading.access == draft.context.access, !reading.refreshing, returnChoice == nil {
            Button("Refresh") { send(.refresh, from: draft.context) }
                .buttonStyle(QuietButtonStyle()).disabled(working)
        }
    }

    private func send(_ intent: AssistantDesk.Intent, from context: AIChoiceContext) {
        guard !working, draft.visible else { return }
        working = true
        readFailed = false
        Task { [draft] in
            if draft.visible { readFailed = !(await store.sendAIIntent(intent, from: context)) }
            working = false
        }
    }
}
