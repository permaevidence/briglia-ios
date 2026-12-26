import BrigliaLink
import SwiftUI

/// The provider should read observable discovery state synchronously. A
/// creation callback opens a flow for this exact main pairing and revision.
struct AssistantNavigation {
    var computers: () -> [AssistantPanel.Computer] = { [] }
    var newAssistant: ((AssistantPanel.Creation) -> Void)?
}

struct AssistantDrawer: View {
    let panel: AssistantPanel
    var close: () -> Void
    var select: (AssistantPanel.Row) -> Void
    var create: ((AssistantPanel.Creation) -> Void)?
    var creation: (AssistantPanel.Section) -> DrawerCreation?
    var present: (DrawerCreation) -> Void
    /// Why "New assistant" of a computer can't be used just now.
    var obstacle: (AssistantPanel.Section) -> AssistantObstacle? = { _ in nil }
    var enabled = true
    /// For an assistant without a chat here: its settings, or why not now.
    var settings: (AssistantSettingsScope.Member) -> AssistantSettingsScope? = { _ in nil }
    var edit: (AssistantSettingsScope) -> Void = { _ in }
    var editObstacle: (AssistantSettingsScope.Member) -> AssistantObstacle? = { _ in nil }
    var connect: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let preferred = typeSize.isAccessibilitySize ? width - 32 : max(280, width * 0.8)
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text("Assistants")
                        .font(.display(.title))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($titleFocused)
                    Spacer(minLength: 0)
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Close"))
                    .accessibilityIdentifier("assistants.close")
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.leading, 20)
                .padding(.trailing, 8)
                .padding(.top, 6)
                .padding(.bottom, 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(panel.sections) { section in
                            if section.id != panel.sections.first?.id {
                                divider.padding(.vertical, 16)
                            }
                            group(section)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .scrollBounceBehavior(.basedOnSize)

                if let connect {
                    divider
                    action("Connect a computer", icon: "qrcode.viewfinder", perform: connect)
                        .accessibilityIdentifier("assistants.connect")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
            }
            .foregroundStyle(Palette.ink)
            .frame(width: max(0, min(420, width - 24, preferred)), height: proxy.size.height)
            .background {
                UnevenRoundedRectangle(bottomTrailingRadius: 28, topTrailingRadius: 28)
                    .fill(Palette.paper)
                    .ignoresSafeArea(.container, edges: .vertical)
                    .shadow(color: .black.opacity(0.13), radius: 22, x: 8)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityAction(.escape) { close() }
            .onAppear { titleFocused = true }
        }
    }

    private var divider: some View {
        Rectangle().fill(Palette.line).frame(height: 0.5).padding(.horizontal, 10)
    }

    @ViewBuilder
    private func group(_ section: AssistantPanel.Section) -> some View {
        switch section.id {
        case .disconnected:
            Text("assistants.kept").modifier(AssistantSectionHeading())
        case .individual where section.name.isEmpty:
            EmptyView()
        case .computer, .individual:
            // Each row says whether it can be reached: another assistant may
            // be there although the first one isn't.
            Label {
                Text(section.name.isEmpty ? L("Computer") : section.name)
            } icon: {
                Image(systemName: "desktopcomputer")
            }
            .modifier(AssistantSectionHeading())
        }

        ForEach(section.rows) { row in
            if row.target != nil {
                Button { select(row) } label: { content(row) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
            } else if let member = row.member, let scope = settings(member) {
                Button { edit(scope) } label: { content(row, edits: true) }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .accessibilityIdentifier("assistants.edit")
            } else {
                // Its state already says that the computer can't be reached.
                content(row, because: section.unreachable ? nil : row.member.flatMap(editObstacle))
                    .accessibilityElement(children: .combine)
            }
        }
        if let scope = section.creation, let create {
            action("New assistant", icon: "plus") { create(scope) }
                .accessibilityHint(Text(section.name))
                .id(scope.revision)
        } else if let request = creation(section) {
            action(request.recovering ? "Resume assistant creation" : "New assistant",
                   icon: request.recovering ? "arrow.clockwise" : "plus") { present(request) }
                .accessibilityHint(Text(section.name))
                .accessibilityIdentifier(request.recovering ? "assistants.resume" : "assistants.create")
                .id(request.pending?.operationID ?? request.source.revision)
                .disabled(!enabled)
        } else if let obstacle = obstacle(section) {
            unavailable("New assistant", icon: "plus", because: obstacle)
                .accessibilityIdentifier("assistants.create.why")
        }
    }

    /// Not a button: the reason is there without a tap.
    private func unavailable(_ title: LocalizedStringKey, icon: String, because obstacle: AssistantObstacle) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3.weight(.medium))
                .foregroundStyle(Palette.inkFaint)
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Palette.inkFaint)
                Text(verbatim: obstacle.text).font(.caption).foregroundStyle(Palette.inkSoft)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func content(_ row: AssistantPanel.Row, edits: Bool = false, because obstacle: AssistantObstacle? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                AssistantPortrait(portrait: row.portrait, accent: row.accent, size: 44, kept: row.state == .disconnected)
                if !typeSize.isAccessibilitySize { details(row, because: obstacle) }
                Spacer(minLength: 0)
                if row.selected && differentiate {
                    Image(systemName: "checkmark").foregroundStyle(Palette.chestnut).accessibilityHidden(true)
                }
                if edits { Text("manage.edit").font(.subheadline).foregroundStyle(Palette.chestnut) }
                AssistantUnreadBadge(count: row.unread)
            }
            if typeSize.isAccessibilitySize { details(row, because: obstacle) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(row.selected ? Palette.cream.opacity(0.65) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
    }

    private func details(_ row: AssistantPanel.Row, because obstacle: AssistantObstacle?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // To the eye, the heading above says "No longer connected".
            let ended = row.state == .disconnected
            Text(row.name).font(.body.weight(.semibold))
                .accessibilityLabel(Text(verbatim: ended ? row.name + ", " + L("No longer connected") : row.name))
            if !ended { AssistantStateLabel(state: row.state) }
            if row.target == nil, !row.state.notRunning {
                Text("Chat not connected yet")
                    .font(.caption).foregroundStyle(Palette.inkSoft)
            }
            if let obstacle {
                Text(verbatim: obstacle.text).font(.caption).foregroundStyle(Palette.inkSoft)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func action(_ title: LocalizedStringKey, icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .frame(width: 44)
                    .accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Palette.chestnut)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AssistantSectionHeading: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

struct AssistantUnreadBadge: View {
    let count: Int
    var otherChats = false

    var body: some View {
        if let text = AssistantPanel.badge(count) {
            Text(text)
                .font(.caption.weight(.bold).monospacedDigit())
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(Palette.onChestnut)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .frame(minWidth: 20, minHeight: 20)
                .background(Palette.chestnut, in: Capsule())
                .fixedSize()
                .accessibilityLabel(Text(String(format: otherChats ? L("assistants.otherUnread") : L("assistants.unread"),
                                                count.formatted())))
        }
    }
}

struct AssistantStateLabel: View {
    let state: AssistantPanel.State
    var legacyHeader = false

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text).font(.caption).foregroundStyle(Palette.inkSoft)
        }
    }

    private var color: Color {
        switch state {
        case .ready: Palette.ok
        case .working: Palette.chestnut
        case .failed: Palette.warn
        default: Palette.inkFaint
        }
    }

    private var text: LocalizedStringKey {
        switch state {
        case .ready: "Ready"
        case .working: "Working"
        case .off: "assistants.off"
        case .failed: "assistants.failed"
        case .unknown: "Not known yet"
        case .connecting: "Connecting…"
        case .unreachable: legacyHeader ? "Computer offline" : "Not reachable"
        case .disconnected: "No longer connected"
        }
    }
}

extension AssistantPanel.Portrait {
    /// The full-length picture. Its background is the app's own.
    var still: String { "Assistant" + rawValue.capitalized }
}

/// The way out and the computer's name, over the same two forms.
struct AssistantFormHeader: View {
    let computer: String
    let closes: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let word = Text(closes ? L("Close") : L("Cancel"))
            .font(.body.weight(.semibold))
            .frame(minWidth: 44, minHeight: 44)
        let button = Button(action: action) { word.contentShape(Rectangle()) }
            .foregroundStyle(Palette.chestnut)
            .keyboardShortcut(.cancelAction)
        let name = Text(verbatim: computer)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
        if typeSize.isAccessibilitySize {
            VStack(spacing: 4) { button; name }
        } else {
            // As wide on both sides: the name stands in the middle.
            HStack(spacing: 10) {
                button
                name.frame(maxWidth: .infinity)
                word.hidden()
            }
        }
    }
}

/// The name in the forms of a new and of an existing assistant.
struct AssistantNameField: View {
    let name: Binding<String>
    let problem: String?
    let identifier: String
    /// The name was only suggested: the first letter typed replaces it.
    var suggested = false
    let naming: FocusState<Bool>.Binding
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stack = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 12))
        VStack(spacing: 6) {
            Card(padding: 12) {
                stack {
                    Text("Name").fontWeight(.semibold).accessibilityHidden(true)
                    TextField("Name", text: name)
                        .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .onSubmit { naming.wrappedValue = false }
                        .focused(naming)
                        .accessibilityIdentifier(identifier)
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
                .onTapGesture { naming.wrappedValue = true }
            }
            if let problem {
                Text(verbatim: problem).font(.footnote).foregroundStyle(Palette.stop)
            }
        }
        .onChange(of: naming.wrappedValue) { _, editing in
            guard editing, suggested else { return }
            // After the tap has set the cursor.
            DispatchQueue.main.async {
                UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
            }
        }
    }
}

/// One character to choose, in the same two forms.
struct AssistantCharacterButton: View {
    let character: AssistantCharacter
    let selected: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
        let label = character.rawValue.capitalized
        Button(action: action) {
            Image("Assistant" + label)
                .resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .padding(3)
                .frame(minHeight: 52)
                .background(selected ? Palette.cream : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Palette.onChestnut, Palette.chestnut)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

/// Focus the circular crop on the face in each full-length still. The
/// display name can change freely without changing the character.
struct AssistantPortrait: View {
    let portrait: AssistantPanel.Portrait?
    let accent: AssistantAccent
    let size: CGFloat
    /// Of a chat that is no longer connected. Without a known picture it
    /// gets a neutral one, not Bree's.
    var kept = false

    var body: some View {
        if let portrait {
            let crop = framing(portrait)
            let side = size * crop.zoom
            Image(portrait.still)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)
                .offset(x: side * (0.5 - crop.x), y: side * (0.5 - crop.y))
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Palette.line, lineWidth: 0.5))
                .accessibilityHidden(true)
        } else if kept {
            Image(systemName: "pawprint.fill")
                .font(.system(size: size * 0.42))
                .foregroundStyle(Palette.inkFaint)
                .frame(width: size, height: size)
                .background(Palette.surface, in: Circle())
                .overlay(Circle().strokeBorder(Palette.line, lineWidth: 0.5))
                .accessibilityHidden(true)
        } else {
            Avatar(accent: accent, size: size)
        }
    }

    private func framing(_ portrait: AssistantPanel.Portrait) -> (zoom: CGFloat, x: CGFloat, y: CGFloat) {
        switch portrait {
        case .bree: (2.35, 0.56, 0.32)
        case .ginger: (2.15, 0.56, 0.31)
        case .tofu: (1.95, 0.55, 0.31)
        case .domino: (2.2, 0.54, 0.32)
        case .rigatoni: (2.15, 0.54, 0.31)
        case .hugo: (1.8, 0.51, 0.34)
        case .mango: (2.4, 0.52, 0.31)
        case .verdi: (2.5, 0.56, 0.32)
        }
    }
}
