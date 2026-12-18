import Foundation
import Observation

/// (Media slice) photos and videos being prepared for the composer: shown in
/// the tray with their progress, cancelled with their ×, and given to the
/// composer only if the chat they were chosen in is still the chat on the
/// screen when they are ready (`place`). Nothing here is kept: a restart
/// forgets the work (`MediaScratch.sweep` removes what it left).
/// (Build 3) where a video's preparation hands its tray thumbnail: set for
/// the work of one item (a task-local value), so the work's signature is
/// unchanged. Outside `MediaQueue`, whose isolation is the interface's: the
/// preparation reads it off that thread.
enum MediaPosterSink {
    @TaskLocal static var current: (@Sendable (Data) -> Void)?
}

@MainActor
@Observable
final class MediaQueue {
    struct Item: Identifiable, Equatable {
        let id: UUID
        let name: String
        let kind: PickedFile.Kind
        /// The chat it was chosen in (`AppStore.composerPlace`).
        let place: String
        /// 0…1 for a video being compressed; nil while it is read.
        var progress: Double?
        /// (Build 3) a video's thumbnail, once made (before compressing).
        var poster: Data? = nil
    }

    private(set) var items: [Item] = []
    /// What could not be prepared, said once by the screen (then nil).
    var refusal: MediaRefusal?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    nonisolated init() {}

    func items(in place: String) -> [Item] { items.filter { $0.place == place } }

    /// Begins preparing one file chosen in `place`. `work` reads and
    /// compresses it (off the interface's thread) and reports its progress;
    /// `deliver` gets the result on the interface's thread (it checks that
    /// the chat is still the one). A cancelled or refused file gives nothing.
    func begin(name: String, kind: PickedFile.Kind, place: String,
               work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal>,
               deliver: @escaping @MainActor (PickedFile, _ place: String) -> Void) {
        let id = UUID()
        items.append(Item(id: id, name: name, kind: kind, place: place, progress: kind == .video ? 0 : nil))
        let report: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.progress(id, value) }
        }
        let poster: @Sendable (Data) -> Void = { [weak self] data in
            Task { @MainActor in self?.poster(id, data) }
        }
        // Detached (off the interface's thread), and the task the × cancels:
        // the cancellation reaches the work itself.
        tasks[id] = Task.detached(priority: .userInitiated) { [weak self] in
            let result = await MediaPosterSink.$current.withValue(poster) { await work(report) }
            await MainActor.run {
                guard let self, self.tasks.removeValue(forKey: id) != nil else { return }
                self.items.removeAll { $0.id == id }
                switch result {
                case .success(let file): deliver(file, place)
                case .failure(.cancelled): break
                case .failure(let refusal): self.refusal = refusal
                }
            }
        }
    }

    /// The user took it out of the tray: its work stops and leaves nothing.
    func cancel(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        items.removeAll { $0.id == id }
    }

    /// The chat on the screen is `place`: the work of every other chat stops.
    func keep(only place: String) {
        for item in items where item.place != place { cancel(item.id) }
    }

    private func poster(_ id: UUID, _ data: Data) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].poster = data
    }

    private func progress(_ id: UUID, _ value: Double) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        // A step of a percent at least: the screen is not redrawn for less.
        if let old = items[index].progress, abs(old - value) < 0.01, value < 1 { return }
        items[index].progress = value
    }
}
