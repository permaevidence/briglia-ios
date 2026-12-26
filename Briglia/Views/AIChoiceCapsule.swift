import BrigliaLink
import SwiftUI

extension PickerEffort {
    var aiTitle: String {
        switch self {
        case .providerDefault: L("Provider default")
        case .none: L("None")
        case .minimal: L("Minimal")
        case .low: L("Low")
        case .medium: L("Medium")
        case .high: L("High")
        case .xhigh: L("Extra high")
        case .max: L("Max")
        }
    }
}

extension AIChoiceLabel {
    var title: String { effort.map { model + " · " + $0.aiTitle } ?? model }
}

extension AIChoiceRequest.Status {
    func message(_ name: String) -> String {
        switch self {
        case .sending: L("Waiting for your computer…")
        case .pending: String(format: L("Changes when %@ has finished"), name)
        case .applied: L("AI choice applied.")
        case .stale: L("The AI settings changed. Review the current choices.")
        case .failed: L("The AI wasn't changed. Choose again.")
        case .unconfirmed: L("The computer hasn't confirmed this choice.")
        }
    }
}

struct AIChatPresentation {
    let anchor: AIChatAnchor
    let context: AIChoiceContext
    let request: AIChoiceRequest?
    let name: String
    let portrait: AssistantPanel.Portrait?
    let accent: AssistantAccent
}

struct AIChoiceCapsule: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var refresh = AIChoiceRefresh()
    @State private var line = AIChoiceLine()
    @ScaledMetric(relativeTo: .footnote) private var size: CGFloat = 13
    let row: AssistantPanel.Row?
    let open: (ChatSheet) -> Void

    var body: some View {
        // Nothing is known of its AI and nobody there can say it: no button.
        if let entry = AIChoiceEntry(store: store, after: line.last), let row, row.target == entry.anchor.chat,
           entry.context != nil || entry.label != nil || !(row.state == .unreachable || row.state.notRunning) {
            let trigger = scenePhase == .active ? AIChoiceRefresh.Trigger(entry, row: row, in: store) : nil
            capsule(entry, row: row)
                .task(id: trigger) {
                    if let trigger { await refresh.observe(trigger, in: store) }
                }
                .onChange(of: entry, initial: true) { _, now in
                    if line.follow(now) { press(now, row: row) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { line.leave() }
                }
        }
    }

    private func press(_ entry: AIChoiceEntry, row: AssistantPanel.Row) {
        guard AIChoiceEntry(store: store, after: entry) == entry, !entry.refreshing, line.tap(entry) else { return }
        if let context = entry.context {
            open(.ai(.init(anchor: entry.anchor, context: context, request: entry.request, name: row.name,
                           portrait: row.portrait, accent: row.accent)))
        } else {
            open(.aiProvider(entry.anchor))
        }
    }

    private func capsule(_ entry: AIChoiceEntry, row: AssistantPanel.Row) -> some View {
        let title = entry.label?.title ?? (entry.refreshing ? L("Loading…") :
                                           entry.context == nil ? String(format: L("AI for %@"), row.name) : L("Choose a model"))
        let note = entry.status == .applied ? nil : entry.status?.message(row.name)
        return Button { press(entry, row: row) } label: {
            VStack(spacing: 3) {
                HStack(spacing: 5) {
                    Text(title)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(Palette.inkSoft)
                    if entry.refreshing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "chevron.down")
                            .font(.system(size: size * 0.78, weight: .semibold))
                            .foregroundStyle(Palette.chestnut)
                            .fixedSize()
                    }
                }
                .font(.system(size: size))
                .padding(.horizontal, 15).padding(.vertical, 5)
                .background(Palette.sunken, in: Capsule())
                if let note {
                    Text(note).font(.caption).foregroundStyle(Palette.inkSoft)
                        .multilineTextAlignment(.center).lineLimit(2)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(row.state.silent ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(entry.refreshing)
        .accessibilityLabel(Text(String(format: L("AI for %@"), row.name)))
        .accessibilityValue(Text([title, note].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityIdentifier("chat.ai")
        .frame(maxWidth: .infinity, alignment: .center)
    }
}
