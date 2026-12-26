import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// (Build 5) **"Add to Briglia".** The
/// share sheet's extension: it never sends anything and holds no keys and no
/// connection. It copies what was shared into the App Group container as a
/// staged entry for one assistant (`SharedStaging`), commits it, tells a
/// running Briglia (a Darwin notification), says "Added to Briglia — open
/// Briglia to send", and closes. The items are in the composer when Briglia
/// is next in front.
///
/// It does not open Briglia:
/// there is no public way for a share extension to open its app, and the
/// responder-chain way was removed. `tools/release-check.sh` checks that the
/// extension's source and its built binary name no way of opening a link and
/// no call by selector.
final class ShareViewController: UIViewController {
    private var model: ShareModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let model = ShareModel(providers: providers, root: SharedStaging.root())
        // Once only (Done, and the sheet closing by itself).
        var completed = false
        model.finish = { [weak self] in
            guard !completed else { return }
            completed = true
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        model.onCancel = { [weak self] in
            guard !completed else { return }
            completed = true
            self?.extensionContext?.cancelRequest(withError: NSError(domain: "com.permaevidence.briglia.share", code: 1))
        }
        self.model = model
        let host = UIHostingController(rootView: ShareSheet(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        model.start()
    }
}

/// What the sheet shows, and the work behind it.
@MainActor
@Observable
final class ShareModel {
    enum Phase: Equatable {
        /// Briglia is not connected to a computer (or its container is not there).
        case notConnected
        /// More than one assistant: which one.
        case choosing([SharedStaging.Choice])
        case unavailable
        case adding
        /// Staged: "Added to Briglia — open Briglia to send."
        case added(destination: SharedStaging.Choice?, outcome: ItemLoader.Outcome)
        /// Nothing of what was shared could be added.
        case nothing(ItemLoader.Outcome)
        case failed
    }

    private(set) var phase: Phase = .adding
    let providers: [NSItemProvider]
    let root: URL?
    var finish: () -> Void = {}
    var onCancel: () -> Void = {}
    private var chooser: SharedStaging.Chooser?

    init(providers: [NSItemProvider], root: URL?) {
        self.providers = providers
        self.root = root
    }

    func start() {
        guard let root else { phase = .notConnected; return }
        switch SharedStaging.offeredTargets(root: root) {
        case .missing: phase = .notConnected
        case .unreadable: phase = .unavailable
        case .value(let list):
            guard let chooser = SharedStaging.Chooser(list, unnamed: L("Separate connection")) else {
                phase = list.targets.isEmpty ? .notConnected : .unavailable
                return
            }
            self.chooser = chooser
            phase = .choosing(chooser.choices)
            if let only = chooser.automatic { add(for: only) }
        }
    }

    func cancel() {
        if case .added = phase { return }
        chooser?.cancel()
        chooser = nil
        onCancel()
    }

    func add(for choice: SharedStaging.Choice) {
        guard case .choosing = phase, let root, let chooser else { return }
        guard chooser.accepts(choice, root: root) else { phase = .unavailable; return }
        phase = .adding
        Task { @MainActor in
            guard !chooser.cancelled else { return }
            guard var draft = try? SharedStaging.begin(root: root) else {
                phase = .failed
                return
            }
            var outcome = await ItemLoader(providers: providers).load(into: &draft)
            guard !chooser.cancelled, !Task.isCancelled else {
                SharedStaging.abandon(draft)
                return
            }
            outcome.textShortened = SharedStaging.textIsShortened(draft.texts)
            guard outcome.files + outcome.texts > 0 else {
                SharedStaging.abandon(draft)
                phase = .nothing(outcome)
                return
            }
            do {
                // The targets are read again: an entry for a chat that ended
                // while the sheet was open is not committed.
                guard try chooser.commit(draft, selection: choice) else {
                    phase = .unavailable
                    return
                }
            } catch {
                SharedStaging.abandon(draft)
                phase = .failed
                return
            }
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(SharedStaging.stagedNotification as CFString), nil, nil, true)
            // Said, then the sheet closes by itself (later when something was
            // left out, so that it can be read; Done closes it at once).
            phase = .added(destination: chooser.automatic == nil ? choice : nil, outcome: outcome)
            let complete = outcome.overLimit == 0 && outcome.refused == 0 && !outcome.textShortened
            try? await Task.sleep(nanoseconds: complete ? 2_500_000_000 : 6_000_000_000)
            finish()
        }
    }
}

struct ShareSheet: View {
    let model: ShareModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    content
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Palette.paper.ignoresSafeArea())
            .navigationTitle(Text("Add to Briglia"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .added = model.phase {
                        EmptyView()
                    } else {
                        Button("Cancel") { model.cancel() }
                    }
                }
            }
        }
        .tint(Palette.chestnut)
    }

    private func destination(_ choice: SharedStaging.Choice) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: choice.name).font(.body.weight(.medium)).foregroundStyle(Palette.ink)
            Text(verbatim: choice.computer).font(.subheadline).foregroundStyle(Palette.inkSoft)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .notConnected:
            Label {
                Text("Briglia is not connected to a computer yet. Open Briglia and connect it first.")
            } icon: {
                Image(systemName: "link.badge.plus")
            }
            .font(.body)
            .foregroundStyle(Palette.ink)
        case .unavailable:
            Text("The chat list is unavailable or has changed. Open Briglia, then share again.")
                .foregroundStyle(Palette.ink)
        case .choosing(let targets):
            Text("Add to which assistant?").font(.headline).foregroundStyle(Palette.ink)
            VStack(spacing: 8) {
                ForEach(targets) { target in
                    Button { model.add(for: target) } label: {
                        HStack {
                            destination(target)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Palette.inkFaint).accessibilityHidden(true)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(minHeight: 50)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("share.target")
                }
            }
        case .adding:
            HStack(spacing: 12) {
                ProgressView()
                Text("Adding…").foregroundStyle(Palette.inkSoft)
            }
        case .added(let choice, let outcome):
            Label {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Added to Briglia — open Briglia to send.")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.ink)
                    if let choice { destination(choice) }
                    if outcome.overLimit > 0 {
                        Text("Only 10 files can go in one message: the rest was not added.").font(.footnote).foregroundStyle(Palette.inkSoft)
                    }
                    if outcome.textShortened {
                        Text("The shared text was too long: only its beginning was added.").font(.footnote).foregroundStyle(Palette.inkSoft)
                    }
                    if outcome.refused > 0 {
                        Text("A file larger than 50 MB, or one that could not be read, was not added.").font(.footnote).foregroundStyle(Palette.inkSoft)
                    }
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.ok)
            }
            Button("Done") { model.finish() }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("share.done")
        case .nothing(let outcome):
            Text(outcome.refused > 0
                 ? L("Nothing could be added: a file is larger than 50 MB or could not be read.")
                 : L("There is nothing here that Briglia can add."))
                .foregroundStyle(Palette.ink)
        case .failed:
            Text("Briglia could not keep what you shared. Try again.").foregroundStyle(Palette.ink)
        }
    }
}

func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }
