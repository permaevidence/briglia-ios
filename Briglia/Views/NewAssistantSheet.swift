import BrigliaLink
import SwiftUI

@MainActor
struct NewAssistantSheet: View {
    private let model: NewAssistantModel
    private let accounts: (AIChoiceContext) -> Void
    private let onCreated: (CreatedAssistant) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var naming: Bool

    init(_ model: NewAssistantModel, accounts: @escaping (AIChoiceContext) -> Void,
         onCreated: @escaping (CreatedAssistant) -> Void) {
        self.model = model
        self.accounts = accounts
        self.onCreated = onCreated
    }

    var body: some View {
        let state = model.state
        let page = model.picker
        let fields = state == .editing || model.paused
        ScrollView {
            VStack(spacing: 16) {
                AssistantFormHeader(computer: model.computerName ?? "", closes: model.hasRequest, action: close)
                Text("New assistant")
                    .font(.display(.largeTitle))
                    .accessibilityAddTraits(.isHeader)
                if fields {
                    characters
                    AssistantNameField(name: Binding(get: { model.name }, set: { model.rename($0) }), problem: model.nameProblem,
                                       identifier: "creation.name", suggested: model.nameIsSuggested, naming: $naming)
                    aiOptions
                } else {
                    outcome(state)
                }
                if fields || state == .waiting {
                    Text("creation.warning")
                        .font(.footnote)
                        .foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                        .accessibilityIdentifier("creation.warning")
                }
                if fields || state == .unconfirmed {
                    action
                }
                if fields, model.outdated {
                    Text("form.outdated").font(.footnote).foregroundStyle(Palette.stop)
                        .accessibilityIdentifier("creation.outdated")
                }
                if model.paused, model.context != nil {
                    Text(verbatim: waiting).font(.footnote).foregroundStyle(Palette.inkSoft)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 520)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .foregroundStyle(Palette.ink)
        .tint(Palette.chestnut)
        .background(Palette.paper)
        .presentationBackground(Palette.paper)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(620), .large])
        .presentationDragIndicator(.visible)
        .sheet(item: Binding(get: { model.picker }, set: { value in
            if value == nil, let page { model.cancelPicker(page) }
        })) { ticket in
            AIChoiceSheet(creating: ticket.context, latest: { model.context }, name: ticket.name, portrait: ticket.portrait) {
                openAccounts(ticket)
            } onChoose: { result in
                guard phase == .active else { return }
                model.accept(result, from: ticket)
            }
            .environment(model.flow.store)
        }
        .onChange(of: state == .created && phase == .active, initial: true) { _, ready in
            guard ready, let completion = model.takeCompletion() else { return }
            close()
            onCreated(completion)
        }
        .onDisappear { model.close() }
    }

    private var waiting: String { model.loading ? L("Loading…") : L("Waiting for your computer…") }

    private var characters: some View {
        VStack(spacing: 10) {
            Text("Choose a character").font(.callout).foregroundStyle(Palette.inkSoft)
            ViewThatFits(in: .horizontal) {
                portraits(model.free)
                VStack(spacing: 8) {
                    let middle = (model.free.count + 1) / 2
                    portraits(Array(model.free.prefix(middle)))
                    portraits(Array(model.free.dropFirst(middle)))
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 6)]) {
                    ForEach(model.free, id: \.rawValue) { portrait($0) }
                }
            }
        }
    }

    private func portraits(_ characters: [AssistantCharacter]) -> some View {
        HStack(spacing: 5) {
            ForEach(characters, id: \.rawValue) { portrait($0) }
        }
    }

    private func portrait(_ character: AssistantCharacter) -> some View {
        let width: CGFloat = typeSize.isAccessibilitySize ? 78 : 44
        return AssistantCharacterButton(character: character, selected: character == model.character,
                                        identifier: "creation." + character.rawValue) {
            naming = false
            model.select(character)
        }
        .frame(minWidth: width, idealWidth: width, maxWidth: 84)
    }

    private var aiOptions: some View {
        VStack(spacing: 4) {
            if let main = model.mainName, let current = model.inheritedModel {
                let title = Text(String(format: L("Same AI as %@"), main)).fontWeight(.semibold)
                let detail = Text(current).foregroundStyle(Palette.inkSoft)
                Button {
                    naming = false
                    model.inherit()
                } label: {
                    Card(padding: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: model.choice == nil ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(Palette.chestnut).accessibilityHidden(true)
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 10) {
                                    title.fixedSize()
                                    Spacer(minLength: 0)
                                    detail.fixedSize()
                                }
                                VStack(alignment: .leading, spacing: 4) { title; detail }
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(minHeight: 28)
                    }
                }
                .buttonStyle(.plain)
                .multilineTextAlignment(.leading)
                .accessibilityAddTraits(model.choice == nil ? .isSelected : [])
                .accessibilityIdentifier("creation.inherit")
            }
            if model.context == nil {
                // They fill in by themselves.
                ProgressView { Text(verbatim: waiting).font(.footnote).foregroundStyle(Palette.inkSoft) }
                    .frame(minHeight: 52)
                    .accessibilityIdentifier("creation.loading")
            } else {
                Button {
                    naming = false
                    model.chooseAI()
                } label: {
                    VStack(spacing: 4) {
                        Text("Choose a different AI")
                        if let choice = model.choice {
                            Label(AIChoiceLabel(choice.choice.selection, in: choice.context.snapshot).title, systemImage: "checkmark")
                                .font(.subheadline)
                        }
                    }
                }
                .buttonStyle(QuietButtonStyle())
                .disabled(model.paused)
                .opacity(model.paused ? 0.5 : 1)
                .accessibilityAddTraits(model.choice == nil ? [] : .isSelected)
                .accessibilityIdentifier("creation.chooseAI")
            }
            if let choice = model.choice, !model.paused, !choice.valid(in: model.flow.store) {
                Text("The AI settings changed. Review the current choices.")
                    .font(.footnote).foregroundStyle(Palette.stop)
            }
        }
    }

    @ViewBuilder private var action: some View {
        let displayed = model.button
        if !model.hasRequest || displayed != nil {
            Button {
                guard let displayed, phase == .active else { return }
                naming = false
                Task { await model.apply(displayed) }
            } label: {
                Text(model.hasRequest ? L("Try again") : String(format: L("Create %@"), model.finalName))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(PrimaryButtonStyle())
            .clipShape(Capsule())
            .disabled(displayed == nil)
            .opacity(displayed == nil ? 0.5 : 1)
            .accessibilityIdentifier("creation.apply")
        }
    }

    @ViewBuilder private func outcome(_ state: NewAssistantModel.State) -> some View {
        if model.hasRequest { Text(model.finalName).font(.headline) }
        if state == .waiting {
            ProgressView("Waiting for your computer…")
        } else {
            Text(state.message).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        if state == .empty {
            Button("Accounts and keys") { openAccounts(nil) }.buttonStyle(QuietButtonStyle())
        }
    }

    private func openAccounts(_ page: NewAssistantModel.Picker?) {
        guard phase == .active, let context = model.accounts(from: page) else { return }
        dismiss()
        accounts(context)
    }

    private func close() {
        model.close()
        dismiss()
    }
}

private extension NewAssistantModel.State {
    var message: String {
        switch self {
        case .editing, .waiting: ""
        case .loading: L("Loading…")
        case .empty: L("Set up a provider in Accounts and keys.")
        case .unsupported: L("creation.unsupported")
        case .updateHost, .rejected(.updateHost): L("Update Briglia for Mac on this computer first. If it's already up to date, restart the computer.")
        case .unavailable: L("creation.unavailable")
        case .busy: L("creation.busy")
        case .rejected(.busy): L("change.busy")
        case .full, .rejected(.full): L("creation.full")
        case .unconfirmed, .rejected(.expired): L("creation.unconfirmed")
        case .created: L("creation.created")
        case .stale, .rejected(.stale), .rejected(.conflict): L("creation.changed")
        case .rejected(.nameTaken): L("This name is already in use. Choose another one.")
        case .rejected(.characterTaken): L("This character is already in use. Choose another one.")
        case .rejected: L("creation.failed")
        }
    }
}
