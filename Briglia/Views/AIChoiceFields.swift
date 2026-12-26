import BrigliaLink
import SwiftUI

@MainActor
struct AIChoiceFields: View {
    let draft: AIChoiceDraft

    var body: some View {
        VStack(spacing: 0) {
            provider
            if let row = draft.provider {
                divider
                models(row)
                if draft.custom { anotherModel }
                if let model = draft.model {
                    divider
                    efforts(model)
                }
                if draft.isRouter {
                    divider
                    hosts
                }
            }
        }
        .padding(.horizontal, 16)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5)
        }
    }

    private var divider: some View { Rectangle().fill(Palette.line).frame(height: 0.5) }

    private var provider: some View {
        let options = draft.context.snapshot.providers
        return Menu {
            ForEach(options, id: \.id) { item in
                option(providerTitle(item), checked: item.id == draft.provider?.id) {
                    draft.selectProvider(item.id)
                }
            }
        } label: {
            field(L("Provider"), draft.provider.map(providerTitle) ?? L("Choose a provider"))
        }
        .accessibilityIdentifier("ai.provider")
    }

    private func providerTitle(_ item: PickerProvider) -> String {
        let duplicate = draft.context.snapshot.providers.contains { $0.id != item.id && $0.label == item.label }
        return duplicate ? item.label + " · " + item.id : item.label
    }

    private func models(_ provider: PickerProvider) -> some View {
        let title = draft.custom ? L("Another model…") : draft.model.map(provider.modelTitle) ?? L("Choose a model")
        return Menu {
            ForEach(provider.models, id: \.id) { model in
                option(provider.modelTitle(model), checked: !draft.custom && model.id == draft.modelID) {
                    draft.selectModel(model.id)
                }
            }
            if draft.isRouter {
                Divider()
                option(L("Another model…"), checked: draft.custom) { draft.enterModel("") }
            }
        } label: {
            field(L("Model"), title)
        }
        .accessibilityIdentifier("ai.model")
    }

    private var anotherModel: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("OpenRouter model ID", text: Binding(get: { draft.modelID }, set: { draft.enterModel($0) }),
                      axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .accessibilityIdentifier("ai.modelID")
            if let row = draft.listing?.model, row.label != row.id {
                Text(row.label).font(.footnote).foregroundStyle(Palette.inkSoft)
            }
        }
        .padding(.bottom, 12)
    }

    private func efforts(_ model: PickerModel) -> some View {
        Menu {
            ForEach(model.efforts, id: \.rawValue) { value in
                option(value.aiTitle, checked: draft.effort == value) { draft.selectEffort(value) }
            }
        } label: {
            field(L("Thinking effort"), draft.effort?.aiTitle ?? "")
        }
        .accessibilityIdentifier("ai.effort")
    }

    @ViewBuilder private var hosts: some View {
        switch draft.hosts {
        case .ready(let listing):
            Menu {
                ForEach(draft.hostChoices, id: \.value) { host in
                    option(hostTitle(host, listing), checked: draft.host == host) { draft.selectHost(host) }
                }
            } label: {
                field(L("Hosted by"), draft.host.map { hostTitle($0, listing) } ?? "", disclosure: true)
            }
            .accessibilityIdentifier("ai.host")
        case .loading:
            field(L("Hosted by"), L("Asking OpenRouter…"), interactive: false)
        case .failed, .stale:
            VStack(spacing: 0) {
                let message = draft.hosts == .stale ? L("The list of companies changed.") : L("Couldn't get the list from OpenRouter.")
                field(L("Hosted by"), message, interactive: false)
                Button("Try again") { draft.lookUpAgain() }
                    .buttonStyle(QuietButtonStyle())
            }
        case .invalid, .none:
            Text("Copy the model's name from openrouter.ai, for example deepseek/deepseek-v4.1-flash-1214.")
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .font(.footnote).foregroundStyle(Palette.inkSoft)
        }
    }

    private func hostTitle(_ host: PickerHost, _ listing: PickerHosts) -> String {
        switch host {
        case .automatic: return L("Automatic · OpenRouter")
        case .remembered: return L("Remembered choice")
        case .preset:
            guard let slug = listing.model?.preset else { return L("Recommended") }
            let name = listing.rows.first { $0.slug == slug }?.name ?? slug
            return String(format: L("%@ · Recommended"), name)
        case .company(let slug):
            guard let row = listing.rows.first(where: { $0.slug == slug }) else { return slug }
            let duplicate = listing.rows.contains { $0.slug != slug && $0.name == row.name }
            let name = duplicate ? row.name + " · " + slug : row.name
            return row.degraded ? String(format: L("%@ · slower than usual"), name) : name
        }
    }

    private func option(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if checked { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func field(_ title: String, _ value: String, disclosure: Bool = false,
                       interactive: Bool = true) -> some View {
        let label = Text(title).foregroundStyle(Palette.ink)
        let detail = Text(value).foregroundStyle(Palette.inkSoft)
        return HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    label.fixedSize()
                    Spacer(minLength: 0)
                    detail.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    label
                    detail
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if interactive {
                Image(systemName: disclosure ? "chevron.right" : "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(Palette.inkFaint).fixedSize()
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
    }
}
