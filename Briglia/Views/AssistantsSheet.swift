import SwiftUI

/// Switch between paired assistants, or pair another one.
struct AssistantsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var onAdd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Assistants")
                .font(.display(.title2))
                .foregroundStyle(Palette.ink)
                .padding(.horizontal, 20)
                .padding(.top, 26)
                .padding(.bottom, 12)

            VStack(spacing: 0) {
                ForEach(store.assistants) { assistant in
                    Button { store.select(assistant); dismiss() } label: { row(assistant) }
                        .buttonStyle(.plain)
                    Rectangle().fill(Palette.line).frame(height: 0.5).padding(.leading, 82)
                }
                // On the real link layer the phone is connected to one
                // assistant at a time for now.
                if !(store.isLive && store.hasConnection) {
                Button(action: onAdd) {
                    HStack(spacing: 14) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.title3)
                            .foregroundStyle(Palette.chestnut)
                            .frame(width: 48, height: 48)
                            .background(Palette.cream, in: Circle())
                        Text("Add an assistant").font(.body.weight(.medium)).foregroundStyle(Palette.chestnut)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .frame(minHeight: 72)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                }
            }

            Text("Each assistant is paired on its own, with the code its computer shows. They don't see each other's chats.")
                .font(.footnote)
                .foregroundStyle(Palette.inkSoft)
                .padding(.horizontal, 20)
                .padding(.top, 10)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.paper)
        .presentationDetents([.height(CGFloat(store.assistants.count) * 72 + 215)])
        .presentationDragIndicator(.visible)
    }

    private func row(_ assistant: Assistant) -> some View {
        HStack(spacing: 14) {
            Avatar(accent: assistant.accent, size: 48, ring: assistant.id == store.currentID)
            VStack(alignment: .leading, spacing: 2) {
                Text(assistant.name).font(.body.weight(.semibold)).foregroundStyle(Palette.ink)
                if assistant.unread > 0, !assistant.preview.isEmpty {
                    Text(assistant.preview).font(.subheadline).foregroundStyle(Palette.inkSoft).lineLimit(1)
                } else {
                    StateLine(state: assistant.state)
                }
            }
            Spacer(minLength: 8)
            if assistant.unread > 0 {
                Text("\(assistant.unread)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Palette.onChestnut)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Palette.chestnut, in: Circle())
            } else if assistant.id == store.currentID {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Palette.chestnut)
            }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 72)
        .contentShape(Rectangle())
    }
}
