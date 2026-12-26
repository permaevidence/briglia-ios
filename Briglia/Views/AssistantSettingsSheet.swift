import BrigliaLink
import LocalAuthentication
import SwiftUI
import UIKit

// Keep the device adapter out of the model test bundle. One instance and
// one context per gesture, with the system's device passcode fallback.
@MainActor
private final class DeviceOwnerCheck: AssistantOwnerCheck {
    private let context = LAContext()

    var hasPasscode: Bool {
        var problem: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem)
            || problem?.domain != LAError.errorDomain || problem?.code != LAError.Code.passcodeNotSet.rawValue
    }

    func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            completion(false)
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(format: L("manage.reason"), name)) { @Sendable success, error in
            let verified = success && error == nil
            Task { @MainActor in completion(verified) }
        }
    }

    func cancel() { context.invalidate() }
}

extension AssistantSettingsFlow {
    convenience init(store: AppStore) {
        self.init(store: store, makeCheck: { DeviceOwnerCheck() })
    }
}

@MainActor
struct AssistantSettingsSheet: View {
    let model: AssistantSettingsModel
    let onApplied: (AssistantSettingsModel.Completion) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var naming: Bool
    @AccessibilityFocusState private var readingTitle: Bool

    init(_ model: AssistantSettingsModel, onApplied: @escaping (AssistantSettingsModel.Completion) -> Void) {
        self.model = model
        self.onApplied = onApplied
    }

    private var entry: ComputerDirectory.Entry { model.scope.entry }
    private var deleting: Bool {
        switch model.state {
        case .review, .denied, .noPasscode, .authenticating, .confirmed: true
        default: false
        }
    }

    var body: some View {
        let state = model.state
        ScrollView {
            VStack(spacing: 18) {
                AssistantFormHeader(computer: model.scope.computerLabel, closes: model.hasRequest && !deleting) {
                    if deleting { model.cancelReview() } else { close() }
                }
                identity
                if deleting {
                    warning
                    verification(state)
                } else if state == .editing || model.paused {
                    editor
                } else {
                    status(state)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .id(deleting)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .multilineTextAlignment(.center)
        .foregroundStyle(Palette.ink)
        .tint(Palette.chestnut)
        .background(Palette.paper)
        .presentationBackground(Palette.paper)
        .presentationDragIndicator(.visible)
        .onChange(of: deleting) { _, _ in readingTitle = true }
        .onChange(of: phase, initial: true) { _, next in
            model.activityChanged(active: next == .active, background: next == .background)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            model.activityChanged(active: false, background: true)
        }
        .onChange(of: state) { _, _ in model.reconcile() }
        .onChange(of: state == .applied && phase == .active, initial: true) { _, ready in
            guard ready, let completion = model.takeCompletion() else { return }
            close()
            onApplied(completion)
        }
        .onDisappear { model.close() }
    }

    private var identity: some View {
        let label = entry.character.rawValue.capitalized
        return VStack(spacing: 6) {
            if AssistantCharacter.allCases.contains(entry.character) {
                Image("Assistant" + label)
                    .resizable().scaledToFit()
                    .frame(height: deleting ? 116 : 92)
                    .accessibilityHidden(true)
            }
            Text(verbatim: deleting ? String(format: L("manage.question"), entry.name)
                                    : String(format: L("manage.title"), entry.name))
                .font(.display(.largeTitle))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($readingTitle)
            if entry.name != label {
                Text(verbatim: String(format: L("manage.character"), label))
                    .font(.subheadline)
                    .foregroundStyle(Palette.inkSoft)
            }
        }
    }

    @ViewBuilder private var editor: some View {
        if let notStarted = model.notStarted {
            Text(verbatim: notStarted).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("manage.notStarted")
        }
        AssistantNameField(name: Binding(get: { model.name }, set: { model.rename($0) }), problem: model.nameProblem,
                           identifier: "manage.name", naming: $naming)
        if !model.free.isEmpty {
            VStack(spacing: 10) {
                Text("Choose a character").font(.callout).foregroundStyle(Palette.inkSoft)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 120 : 70))]) {
                    ForEach(model.choices, id: \.rawValue) { character in
                        AssistantCharacterButton(character: character, selected: model.character == character,
                                                 identifier: "manage." + character.rawValue) {
                            naming = false
                            model.select(character)
                        }
                    }
                }
            }
        }
        applyButton(title: L("Save"), destructive: false)
        if model.outdated {
            Text("form.outdated").font(.footnote).foregroundStyle(Palette.stop)
                .accessibilityIdentifier("manage.outdated")
        }
        if model.paused {
            Text(verbatim: model.obstacle?.text ?? L("Waiting for your computer…"))
                .font(.footnote).foregroundStyle(Palette.inkSoft)
        }
        if let review = model.reviewButton {
            reviewLink(review)
        } else if !model.isMain {
            // It stays while the computer can't answer or a change is typed.
            VStack(spacing: 2) {
                Label("manage.review", systemImage: "trash")
                    .font(.body.weight(.medium)).foregroundStyle(Palette.inkFaint)
                if model.changed {
                    Text("manage.saveFirst").font(.footnote).foregroundStyle(Palette.inkSoft)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("manage.review.why")
        } else if model.scope.directory.entries.count > 1 {
            Text(verbatim: String(format: L("manage.firstStays"), entry.name))
                .font(.footnote).foregroundStyle(Palette.inkSoft)
                .accessibilityIdentifier("manage.firstStays")
        }
    }

    private func reviewLink(_ button: AssistantSettingsModel.Button) -> some View {
        Button {
            guard phase == .active else { return }
            naming = false
            model.reviewDeletion(button)
        } label: {
            Label(button.retry ? L("manage.retryReview") : L("manage.review"), systemImage: "trash")
                .font(.body.weight(.medium))
                .foregroundStyle(Palette.stop)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("manage.review")
    }

    @ViewBuilder private var warning: some View {
        if model.hasRequest {
            Text("manage.retryWarning").font(.callout.weight(.semibold))
        }
        Text(verbatim: String(format: L("manage.loss"), model.scope.directory.name))
            .fixedSize(horizontal: false, vertical: true)
        Text("manage.kept")
            .font(.callout).foregroundStyle(Palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
        // Plain text: on a coloured ground it looked like a button.
        Text("manage.permanent").font(.headline).foregroundStyle(Palette.stop)
    }

    @ViewBuilder private func verification(_ state: AssistantSettingsModel.State) -> some View {
        if state == .authenticating {
            ProgressView("manage.checking")
            Button("Cancel") { model.cancelReview() }.buttonStyle(QuietButtonStyle())
        } else if state == .confirmed {
            Label("manage.verified", systemImage: "checkmark.shield")
                .font(.callout).foregroundStyle(Palette.inkSoft)
            applyButton(title: String(format: L("manage.delete"), entry.name), destructive: true)
        } else {
            if state == .denied {
                Text(verbatim: model.hasRequest ? L("manage.deniedAgain") : L("manage.denied")).foregroundStyle(Palette.stop)
            } else if state == .noPasscode {
                Text("manage.noPasscode").foregroundStyle(Palette.stop)
                    .accessibilityIdentifier("manage.noPasscode")
            }
            let check = model.verificationButton
            Button {
                guard let check, phase == .active else { return }
                model.authenticate(check)
            } label: {
                Label("manage.verify", systemImage: "lock.shield")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(PrimaryButtonStyle())
            .clipShape(buttonShape)
            .disabled(check == nil)
            .accessibilityIdentifier("manage.verify")
        }
    }

    private var buttonShape: RoundedRectangle { RoundedRectangle(cornerRadius: typeSize.isAccessibilitySize ? 16 : 26) }

    private func applyButton(title: String, destructive: Bool) -> some View {
        let displayed = model.applyButton
        return Button(role: destructive ? .destructive : nil) {
            guard phase == .active, let displayed else { return }
            naming = false
            Task { await model.apply(displayed) }
        } label: {
            Text(verbatim: title)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(PrimaryButtonStyle(color: destructive ? Palette.stop : Palette.chestnut))
        .clipShape(buttonShape)
        .disabled(displayed == nil)
        .opacity(displayed == nil ? 0.5 : 1)
        .accessibilityIdentifier(destructive ? "manage.delete" : "manage.save")
    }

    @ViewBuilder private func status(_ state: AssistantSettingsModel.State) -> some View {
        switch state {
        case .waiting: ProgressView("Waiting for your computer…")
        case .busy: ProgressView("creation.busy")
        case .readOnly: Text("manage.readOnly")
        case .unconfirmed:
            Text("manage.unknown")
            if let review = model.reviewButton {
                reviewLink(review)
            } else if model.applyButton != nil {
                Text(verbatim: String(format: L("manage.proposal"), model.finalName, model.character.rawValue.capitalized))
                applyButton(title: L("Try again"), destructive: false)
            }
        case .rejected(.stopFailed): Text("manage.stopFailed")
        case .rejected(.restartFirst): Text("manage.restartFirst")
        case .rejected(.busy): Text("change.busy")
        case .rejected(.expired), .rejected(.stale): Text("manage.unclear")
        case .found: Text(verbatim: model.asksDeletion ? L("manage.isDeleted") : L("manage.isSaved"))
        case .stale where model.delivered: EmptyView()
        case .stale, .rejected(.conflict): Text("manage.stale")
        case .rejected(.nameTaken): Text("This name is already in use. Choose another one.")
        case .rejected(.characterTaken): Text("This character is already in use. Choose another one.")
        case .unchanged, .rejected: Text("manage.failed")
        default: EmptyView()
        }
    }

    private func close() {
        model.close()
        dismiss()
    }
}
