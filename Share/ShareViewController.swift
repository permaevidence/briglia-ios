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
        model.cancel = { [weak self] in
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
        case choosing([SharedStaging.Target])
        case adding
        /// Staged: "Added to Briglia — open Briglia to send."
        case added(name: String, outcome: ItemLoader.Outcome)
        /// Nothing of what was shared could be added.
        case nothing(ItemLoader.Outcome)
        case failed
    }

    private(set) var phase: Phase = .adding
    let providers: [NSItemProvider]
    let root: URL?
    var finish: () -> Void = {}
    var cancel: () -> Void = {}

    init(providers: [NSItemProvider], root: URL?) {
        self.providers = providers
        self.root = root
    }

    func start() {
        guard let root, let targets = SharedStaging.readTargets(root: root)?.targets, !targets.isEmpty else {
            phase = .notConnected
            return
        }
        if targets.count == 1 { add(for: targets[0]) } else { phase = .choosing(targets) }
    }

    func add(for target: SharedStaging.Target) {
        guard let root else { return }
        phase = .adding
        Task { @MainActor in
            guard var draft = try? SharedStaging.begin(root: root) else {
                phase = .failed
                return
            }
            var outcome = await ItemLoader(providers: providers).load(into: &draft)
            outcome.textShortened = SharedStaging.textIsShortened(draft.texts)
            guard outcome.files + outcome.texts > 0 else {
                SharedStaging.abandon(draft)
                phase = .nothing(outcome)
                return
            }
            do {
                // The targets are read again: an entry for a chat that ended
                // while the sheet was open is not committed.
                guard SharedStaging.readTargets(root: root)?.targets.contains(target) == true else {
                    SharedStaging.abandon(draft)
                    phase = .notConnected
                    return
                }
                try SharedStaging.commit(draft, for: target)
            } catch {
                SharedStaging.abandon(draft)
                phase = .failed
                return
            }
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(SharedStaging.stagedNotification as CFString), nil, nil, true)
            // Said, then the sheet closes by itself (later when something was
            // left out, so that it can be read; Done closes it at once).
            phase = .added(name: target.name, outcome: outcome)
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
            VStack(alignment: .leading, spacing: 16) {
                content
                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.paper.ignoresSafeArea())
            .navigationTitle(Text("Add to Briglia"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .adding = model.phase {
                        EmptyView()
                    } else if case .added = model.phase {
                        EmptyView()
                    } else {
                        Button("Cancel") { model.cancel() }
                    }
                }
            }
        }
        .tint(Palette.chestnut)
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
        case .choosing(let targets):
            Text("Add to which assistant?").font(.headline).foregroundStyle(Palette.ink)
            VStack(spacing: 8) {
                ForEach(targets, id: \.assistant) { target in
                    Button { model.add(for: target) } label: {
                        HStack {
                            Text(target.name.isEmpty ? "Briglia" : target.name).foregroundStyle(Palette.ink)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Palette.inkFaint)
                        }
                        .padding(.horizontal, 16)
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
        case .added(_, let outcome):
            Label {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Added to Briglia — open Briglia to send.")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.ink)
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
