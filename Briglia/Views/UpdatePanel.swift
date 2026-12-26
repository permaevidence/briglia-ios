import SwiftUI

/// With an openStatus action this is the compact header row. The same
/// button, captured question and submission path serve both surfaces.
struct UpdatePanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var question: UpdateCard.Request?
    var openStatus: (() -> Void)?
    var inFront = false

    var body: some View {
        let card = store.updateCard
        let visible = card?.banner != nil && openStatus != nil
        VStack(spacing: 0) {
            if let card {
                if let openStatus {
                    if visible { banner(card, open: openStatus).transition(.opacity) }
                } else {
                    status(card)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: visible)
        .task(id: visible && inFront && phase == .active) {
            guard visible, inFront, phase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if !Task.isCancelled { store.refreshRemote() }
            }
        }
        .onChange(of: phase) { _, next in
            if openStatus != nil, next == .active { store.refreshRemote() }
        }
        .onChange(of: store.target) { _, _ in question = nil }
        .alert(question?.message == nil ? L("Cancel the update?") : L("Update Briglia?"),
               isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
               presenting: question) { request in
            if request.message != nil {
                Button(L("update.confirm.install")) { store.submit(request) }
                Button("Not now", role: .cancel) {}
            } else {
                Button("Cancel update", role: .destructive) { store.submit(request) }
                Button("Keep", role: .cancel) {}
            }
        } message: { request in
            if let message = request.message { Text(message) }
        }
    }

    private func status(_ card: UpdateCard) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(card.versions, id: \.self) { version in
                    Text(version).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink)
                }
                Text(card.headline).font(.subheadline).foregroundStyle(Palette.ink)
                    .accessibilityIdentifier("status.update.headline")
                if let detail = card.detail { Text(detail).font(.footnote).foregroundStyle(Palette.inkSoft) }
                action(card)
                if let note = card.note { Text(note).font(.footnote).foregroundStyle(Palette.inkSoft) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func banner(_ card: UpdateCard, open: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.bannerHeadline).font(.footnote.weight(.medium)).foregroundStyle(Palette.ink)
                    if !card.refusalOnly, let note = card.bannerNote {
                        Text(note).font(.caption).foregroundStyle(Palette.inkSoft)
                    }
                }
                .multilineTextAlignment(.leading)
                // As many lines as the sentence needs, also with a long name.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("chat.update.banner")
            .accessibilityLabel(Text(card.bannerHeadline))
            .accessibilityValue(Text(card.refusalOnly ? "" : card.bannerNote ?? ""))
            action(card)
            if let key = card.closeKey {
                let scope = store.updateScope
                Button {
                    store.updateActions.close(key, in: scope)
                } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.semibold))
                        .frame(width: 40, height: 44).contentShape(Rectangle())
                }
                .foregroundStyle(Palette.inkSoft)
                .accessibilityLabel(Text("Close"))
                .accessibilityIdentifier("chat.update.close")
            }
        }
        .buttonStyle(.plain)
        // A bar, like the title bars of iOS: beyond this its text would take
        // the chat's place on a small iPhone. A tap opens Status, in full size.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.leading, 18)
        .padding(.trailing, card.closeKey == nil ? 18 : 6)
        .padding(.vertical, 3)
        .background(card.banner == .progress || card.banner == .outcome ? Palette.sunken : Palette.cream)
    }

    @ViewBuilder private func action(_ card: UpdateCard) -> some View {
        if let button = card.button {
            let compact = openStatus != nil
            let check = button.isCheck
            Button {
                if button == .lookAgain || (button == .tryAgain && card.command == nil) {
                    store.lookAgain()
                } else if let request = card.request(for: store.target, fromBanner: compact) {
                    if request.command == .upgradeCheck { store.submit(request) }
                    else { question = request }
                }
            } label: {
                if card.pending {
                    ProgressView().accessibilityLabel(Text("Waiting for your computer…"))
                } else {
                    Text(button.label())
                        .lineLimit(2)
                        .font(compact || check ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .frame(minHeight: compact ? 44 : 36)
                        .contentShape(Rectangle())
                }
            }
            .foregroundStyle(Palette.chestnut)
            .buttonStyle(.plain)
            .disabled(card.pending)
            .accessibilityIdentifier(compact ? "chat.update.action" : check ? "status.update.check" : "status.update.action")
        }
    }
}
