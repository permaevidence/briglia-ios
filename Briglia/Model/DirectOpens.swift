import Foundation
import Observation

/// One FIFO per scene. A URL arrival, its presentation and the provider
/// callback have separate lifetimes. No "last destination" is remembered.
@MainActor
@Observable
final class DirectOpens {
    struct Prompt: Identifiable {
        enum Content: Equatable {
            case waiting
            case choose([SharedStaging.Choice])
            case preparing
            case problem(String)
        }
        let id = UUID()
        let content: Content
        let intent: AppStore.SelectionIntent?
        /// About the prepared file that waits for its chat, not about the
        /// next one.
        var held = false
    }

    enum Preparation: Sendable {
        case document(PickedFile)
        case media(OpenFile)
        case refused

        init(_ file: OpenFile?) {
            guard let file else { self = .refused; return }
            if file.kind == .file {
                self = file.document().map(Self.document) ?? .refused
            } else {
                self = .media(file)
            }
        }
    }

    // The returned closure requests cancellation. A reader must still
    // complete once, after coordinated access and security scope have ended.
    typealias Completion = @MainActor @Sendable (Preparation) -> Void
    typealias Reader = @MainActor (URL, @escaping Completion) -> @Sendable () -> Void

    private let reader: Reader

    init(reader: @escaping Reader = { url, complete in
        let task = Task.detached(priority: .userInitiated) {
            let result = Preparation(OpenFile.read(url, scratch: MediaScratch.directory))
            await complete(result)
        }
        return { task.cancel() }
    }) {
        self.reader = reader
    }

    private final class Request {
        let id = UUID()
        let url: URL?
        weak var owner: AppStore?
        var offer: ShareIntake.OpenOffer?
        var selected: ShareIntake.OpenSelection?
        var explicit = false
        var cancel: (@Sendable () -> Void)?
        var preparation: Preparation?

        init(_ store: AppStore, url: URL?) {
            owner = store
            self.url = url
        }
        deinit { cancel?() }
    }

    /// MediaQueue retains its delivery closure until the job returns, even
    /// when tray cancellation or a refusal suppresses delivery. Wait for
    /// that release before staging another potentially large original.
    private final class MediaResult {
        var file: PickedFile?
        let finish: @MainActor @Sendable (PickedFile?) -> Void

        init(finish: @escaping @MainActor @Sendable (PickedFile?) -> Void) {
            self.finish = finish
        }

        deinit {
            Task { @MainActor [finish, file] in finish(file) }
        }
    }

    @ObservationIgnored private var requests: [Request] = []
    // Removing a request cancels its worker. Only the worker returning
    // releases this scene's slot, even if its request is long gone.
    @ObservationIgnored private var reading: UUID?
    @ObservationIgnored private var compressing = false
    @ObservationIgnored private var ready: (PickedFile, ShareIntake.OpenSelection)?
    private var batchSize = 0
    var fileNumber: String? {
        guard batchSize > 1, !requests.isEmpty, prompt?.held != true else { return nil }
        return String(format: L("File %d of %d"), batchSize - requests.count + 1, batchSize)
    }
    private(set) var change = UUID()
    private(set) var prompt: Prompt?
    private var problem: String?

    func receive(_ url: URL, store: AppStore, root: URL?) {
        guard url.isFileURL, store.isLive else { return }
        _ = enqueue(url, store: store, root: root)
    }

    /// An externally prepared request has no provider URL to read.
    func enqueue(store: AppStore, root: URL?) -> UUID {
        enqueue(nil, store: store, root: root)
    }

    /// Pin known destinations at arrival, including for files behind a
    /// chooser or delivered before activation. Never use a later singleton
    /// as the default after a partial reading or an earlier multi-chat list.
    private func enqueue(_ url: URL?, store: AppStore, root: URL?) -> UUID {
        let request = Request(store, url: url)
        if store.stateKnown && store.hasConnection {
            offer(request, store: store, root: root)
        } else {
            request.explicit = store.stateKnown || !store.assistants.isEmpty
        }
        batchSize = requests.isEmpty ? 1 : batchSize + 1
        requests.append(request)
        return request.id
    }

    func prepared(_ file: OpenFile?, for id: UUID) {
        guard let request = requests.first(where: { $0.id == id }), request.url == nil,
              request.preparation == nil else { return }
        request.preparation = Preparation(file)
        change = UUID()
    }

    private func start(_ url: URL, for request: Request) {
        let id = request.id
        reading = id
        let cancel = reader(url) { [weak self] result in
            guard let self, self.reading == id else { return }
            self.reading = nil
            if let head = self.requests.first, head.id == id {
                head.cancel = nil
                head.preparation = result
            }
            // Wake the scene even if this was the return of a cancelled
            // coordinator. Only advance knows whether it can present now.
            self.change = UUID()
        }
        if reading == id { request.cancel = cancel }
    }

    private func offer(_ request: Request, store: AppStore, root: URL?) {
        guard ShareIntake.publishTargets(store: store, root: root),
              let offer = ShareIntake.OpenOffer(store: store, root: root) else {
            request.explicit = true
            return
        }
        request.offer = offer
        if !request.explicit, let choice = offer.automatic, offer.resolve(choice, in: store) != nil {
            request.selected = .init(offer: offer, choice: choice)
        } else {
            request.explicit = true
        }
    }

    private func show(_ content: Prompt.Content, intent: AppStore.SelectionIntent? = nil, held: Bool = false) {
        if prompt?.content != content || prompt?.held != held { prompt = Prompt(content: content, intent: intent, held: held) }
    }

    func dismiss(_ id: UUID) {
        guard let shown = prompt, shown.id == id else { return }
        prompt = nil
        if case .problem = shown.content { problem = nil }
        else if shown.held { ready = nil }
        else if !requests.isEmpty { requests.removeFirst() }
        change = UUID()
    }

    func choose(_ choice: SharedStaging.Choice, from id: UUID, store: AppStore) {
        guard let shown = prompt, shown.id == id, case .choose(let choices) = shown.content,
              choices.contains(choice), let request = requests.first, request.owner === store,
              let offer = request.offer, request.selected == nil, store.voiceOrigin == nil, !store.isRecording,
              store.pairing == nil, store.scannerConsent?.active == nil else { return }
        prompt = nil
        change = UUID()
        guard let target = offer.resolve(choice, in: store) else {
            request.offer = nil
            request.explicit = true
            return
        }
        request.selected = .init(offer: offer, choice: choice)
        // Navigation belongs only to a live, explicit tap. A copy,
        // compression or eligibility callback must never navigate.
        if let intent = shown.intent, store.target != target { store.selectChat(target, ifUnchanged: intent) }
    }

    /// Drive only on a real input change or an explicit retry. The scene
    /// gate also applies to a video that finished during a recording.
    func advance(store: AppStore, root: URL?, active: Bool) {
        // Even while behind an earlier request or off screen, remember
        // the first roster seen on a cold launch.
        for request in requests where request.owner === store && request.offer == nil && !request.explicit {
            if store.stateKnown && store.hasConnection {
                offer(request, store: store, root: root)
            } else if store.stateKnown || !store.assistants.isEmpty {
                request.explicit = true
            }
        }
        guard active, store.isLive, store.voiceOrigin == nil, !store.isRecording,
              store.pairing == nil, store.scannerConsent?.active == nil else {
            prompt = nil
            return
        }
        while problem == nil {
            if let (file, selection) = ready {
                let result = ShareIntake.deliver(file, to: selection, store: store)
                guard result != .waiting else { show(.waiting, held: true); return }
                ready = nil
                report(result)
                continue
            }
            guard let request = requests.first else { prompt = nil; return }
            guard request.owner === store else {
                requests.removeFirst()
                report(.stale)
                continue
            }
            if case .refused? = request.preparation {
                requests.removeFirst()
                report(.refused)
                continue
            }
            // Once a chat is chosen, one that isn't known yet holds up only
            // what is for it.
            guard store.stateKnown || request.selected != nil else {
                if !store.assistants.isEmpty { request.explicit = true }
                show(.waiting)
                return
            }
            guard !store.stateKnown || store.hasConnection else {
                requests.removeFirst()
                problem = L("Connect Briglia to your computer first, then share the file again.")
                break
            }
            if request.selected == nil {
                if let offer = request.offer, let first = offer.choices.first, offer.resolve(first, in: store) == nil {
                    request.offer = nil
                    request.explicit = true
                }
                if request.offer == nil { offer(request, store: store, root: root) }
            }
            guard let selection = request.selected else {
                if let offer = request.offer { show(.choose(offer.choices), intent: store.selection) }
                else { show(.waiting) }
                return
            }
            guard ShareIntake.withRoom(for: selection, store: store, add: { _ in .added }) != .waiting else {
                show(.waiting)
                return
            }
            guard !compressing else { show(.preparing); return }
            guard let preparation = request.preparation else {
                show(.preparing)
                guard let url = request.url, reading == nil else { return }
                let result = ShareIntake.withRoom(for: selection, store: store) { _ in
                    start(url, for: request)
                    return .added
                }
                if result == .added { return }
                requests.removeFirst()
                report(result)
                continue
            }
            requests.removeFirst()
            prompt = nil
            switch preparation {
            case .document(let file):
                report(ShareIntake.deliver(file, to: selection, store: store))
            case .media(let file):
                compressing = true
                let result = MediaResult { [weak self] picked in
                    guard let self else { return }
                    self.compressing = false
                    if let picked { self.ready = (picked, selection) }
                    self.change = UUID()
                }
                report(ShareIntake.open(file, to: selection, store: store) { result.file = $0 })
            case .refused:
                report(.refused)
            }
        }
        if let problem { show(.problem(problem)) }
    }

    private func report(_ result: ShareIntake.OpenResult) {
        switch result {
        case .added, .waiting: break
        case .full: problem = L("Only 10 files can go in one message. Some of what you shared was not added.")
        case .refused: problem = L("A file you shared could not be added: it is larger than 50 MB or could not be read.")
        case .stale: problem = L("The chat changed. The file wasn't added.")
        }
    }
}
