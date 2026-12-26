import struct BrigliaLink.AssistantIdentity
import Foundation
import UniformTypeIdentifiers

/// (Build 5, owner decision of 2026-12-06) the app's side of "Add to
/// Briglia" (`SharedStaging`) and of "Open in Briglia" (a file another app
/// hands over): what was shared goes into the composer of the chat it was
/// shared for, exactly as if the user had picked it with the + button. Photos
/// and videos go through the media queue (compressed, no metadata, "Full
/// quality" offered), a plain file is attached as it is (at most 50 MB), and
/// links and text are added to the composer's text. Nothing is ever sent from
/// here: the user sends.
@MainActor
enum ShareIntake {
    /// Only inputs to destination publication and foreground intake. In
    /// particular neither a desk refresh UUID nor the store repaint counter
    /// is an identity. Keep fields separate even for arbitrary display text.
    struct TargetsKey: Equatable {
        struct Member: Equatable {
            let identity: AssistantIdentity
            let name: Data
        }

        struct Row: Equatable {
            let id: String
            let name: Data
            let computer: Data
            let published: AssistantTarget?
            let current: AssistantTarget?
            let chatKey: String?
            let generation: Int
            let eligible: Bool
            let epoch: Int64?
            let directoryKey: String?
            let heading: Data?
            let revision: Int64?
            let members: [Member]
            let pickerComputer: String?
            let pickerMember: AssistantIdentity?
            let requiredRevision: Int64
            let discovering: Bool
            let deleting: Bool
        }

        let known: Bool
        let selected: String
        let rows: [Row]

        @MainActor init(_ store: AppStore) {
            known = store.stateKnown
            selected = store.currentID
            rows = store.assistants.filter { !$0.state.isDisconnected }.map { row in
                let current = store.captureChat(row.id)
                let report = current.flatMap { store.aiReport(for: $0) }
                let saved = current.flatMap { store.saved(for: $0) }
                let directory = report?.directory ?? current.flatMap { store.lastList(for: $0) }
                let context = report?.picker?.context
                let members = directory?.entries.map { Member(identity: $0.identity, name: Data($0.name.utf8)) } ?? []
                // A child can revoke its row before the next router report.
                let eligible: Bool
                if let router = store.scannerRouter {
                    let route = router.capture(row.id)
                    let child = route.flatMap { router.activeLink(for: $0) }
                    let active = child?.assistants.filter { !$0.state.isDisconnected }
                    eligible = active?.count == 1 && active?.first?.id == row.id
                } else {
                    eligible = current != nil
                }
                // An additional assistant connected by itself never sends a
                // list. Which one it is was saved with its pairing.
                let itself = saved?.computer != nil && saved?.computer != row.id
                let discovering = report?.refreshing == true && directory == nil && context == nil && !itself
                return Row(id: row.id, name: Data(row.name.utf8), computer: Data(row.computer.utf8),
                           published: row.chatTarget, current: current, chatKey: store.chatKey(of: row.id),
                           generation: store.deletions(of: row.id), eligible: eligible,
                           epoch: report?.access?.owner.pairing ?? saved?.pairing,
                           directoryKey: directory?.computer.hex, heading: directory.map { Data($0.name.utf8) },
                           revision: directory?.revision, members: members, pickerComputer: context?.computer.hex,
                           pickerMember: context?.target,
                           requiredRevision: max(report?.receipt?.revision ?? 0, report?.enrollmentResult?.revision ?? 0),
                           discovering: discovering,
                           deleting: report?.pending?.action.kind == .delete)
            }
        }
    }

    private struct Destination {
        let name: String
        let computer: String?
        let binding: UUID?
    }

    /// Reuse the drawer's grouping and numbering. The drawer can fall back
    /// to individual rows on a conflict. For publication wait for a complete
    /// reading instead, without changing the last good tokens or entries.
    /// `published`: the last good list.
    private static func verifiedDestinations(store: AppStore, places: [String: String],
                                             published: SharedStaging.Targets?) -> [String: Destination]? {
        if let router = store.scannerRouter {
            let active = router.assistants.filter { !$0.state.isDisconnected }
            guard active.count == places.count, active.allSatisfy({ places[$0.id] != nil }) else { return nil }
        }
        let computers = store.pairedComputers
        let panel = AssistantPanel(assistants: store.assistants, selected: nil, computers: computers)
        var result: [String: Destination] = [:]
        var groups = 0
        for section in panel.sections where section.id != .disconnected {
            if case .computer = section.id { groups += 1 }
            for row in section.rows {
                // Unpaired directory members are not eligible chats.
                guard let target = row.target else { continue }
                let id = target.assistant
                guard result[id] == nil, let key = places[id], target.place?.isEmpty == false,
                      store.captureChat(id) == target, store.chatKey(of: id) == key else { return nil }
                let report = store.aiReport(for: target)
                // Off just now: its last list still says which chats these are.
                if section.id == .computer(id), report?.directory == nil, store.lastList(for: target) == nil { return nil }
                if let directory = report?.directory {
                    guard directory.computer.hex == id, section.id == .computer(id),
                          (report?.receipt?.revision ?? 0) <= directory.revision,
                          (report?.enrollmentResult?.revision ?? 0) <= directory.revision else { return nil }
                }
                // Only an opaque comparison value leaves the app. A label,
                // revision or change of foreground chat never changes it.
                func binding(_ computer: String, _ profile: String, _ generation: String) -> UUID? {
                    UUID(uuidString: StableID.make("share-member", computer, profile, generation, key))
                }
                var member: UUID?
                if case .member(let computer, let profile, let generation, _) = row.id {
                    guard let verified = binding(computer, profile, generation) else { return nil }
                    member = verified
                }
                if let context = report?.picker?.context {
                    let identity = context.target
                    guard identity.key?.hex == id,
                          let own = binding(context.computer.hex, identity.id, identity.generation),
                          member == nil || member == own else { return nil }
                    member = own
                } else if member == nil {
                    let saved = store.saved(for: target)
                    if let computer = saved?.computer, let identity = saved?.identity, identity.key?.hex == id {
                        // Connected by itself, without its computer's list.
                        // Its computer can be off: it is the same assistant.
                        member = binding(computer, identity.id, identity.generation)
                    } else if report == nil, published?.places[id] == key,
                              let last = published?.targets.first(where: { $0.assistant == id }), last.binding != nil {
                        // Nothing was read of it yet. The very same chat is
                        // as it was published last, and holds up no other.
                        result[id] = Destination(name: last.name, computer: last.computer, binding: last.binding)
                        continue
                    }
                }
                result[id] = Destination(name: PairingScanner.displayName(row.name),
                                         computer: PairingScanner.displayName(section.name), binding: member)
            }
        }
        guard groups == computers.count, result.count == places.count else { return nil }
        return result
    }

    /// The connected assistants and their chats, as `targets.json` says them;
    /// the tokens are kept while each chat is the same (`SharedStaging`).
    /// Entries for a chat that is gone are deleted.
    ///
    /// (Codex round 1, finding 1) A chat is its pairing's chat (`chatKey`,
    /// which outlives a restart); a local deletion is seen as the count of
    /// deletions growing in this run (the count is memory: it starts again at
    /// 0 at every launch, which is no deletion), and gives the chat a new token
    /// at once. (Finding 2) True only when `targets.json` was read back equal
    /// to what is so now: intake takes nothing otherwise.
    ///
    /// An incomplete reading can only pause the chooser. It cannot replace
    /// the target file or authorize cleanup.
    @discardableResult
    static func publishTargets(store: AppStore, root: URL?, newToken: () -> String = { UUID().uuidString }) -> Bool {
        guard let root else { return false }
        var published = false
        defer {
            if store.isLive && !published { SharedStaging.pauseChoices(root: root) }
        }
        guard store.isLive, store.stateKnown else { return false }
        let connected = store.assistants.filter { !$0.state.isDisconnected }
        var places: [String: String] = [:]
        for assistant in connected {
            guard let key = store.chatKey(of: assistant.id) else { return false }
            guard places[assistant.id] == nil, let target = assistant.chatTarget,
                  target.assistant == assistant.id, target.chat?.isEmpty == false,
                  store.captureChat(assistant.id) == target else { return false }
            places[assistant.id] = key
        }
        // (Codex round 2) a file that is there and cannot be read concludes
        // nothing: neither a new token nor a deletion.
        let old: SharedStaging.Targets?
        switch SharedStaging.loadTargets(root: root) {
        case .unreadable: return false
        case .missing: old = nil
        case .value(let targets):
            guard targets.complete else { return false }
            old = targets
        }
        guard let destinations = verifiedDestinations(store: store, places: places, published: old) else { return false }
        for previous in old?.targets ?? [] {
            let id = previous.assistant
            if let binding = previous.binding, old?.places[id] == places[id],
               destinations[id]?.binding != binding { return false }
        }
        // A deletion in this run: the count grew since it was last seen; and
        // (Codex round 2) a deletion whose new token never reached the disk,
        // in this run or an earlier one (`noteDeletion`, durable).
        // (Codex round 4) the count is taken as seen at once: the deletion is
        // durable in the debt from here, and a retry in this run must not owe
        // it again (that would give up the token chosen for it).
        for assistant in connected {
            let count = store.deletions(of: assistant.id)
            if let seen = seenDeletions[assistant.id], count > seen { noteDeletion(of: assistant.id) }
            seenDeletions[assistant.id] = count
        }
        // (Codex round 3) an owed rotation's new token is chosen once and kept
        // with the debt, before it is written: a retry (a write that took effect
        // and could not be read back) writes the same token, and an entry staged
        // under it meanwhile stays valid.
        // (Codex round 4) the token is bound to the chat it was chosen for: a
        // chat that changed meanwhile (a wipe) gets a token of its own.
        var owed = owedTokens()
        let targets = connected.compactMap { assistant -> SharedStaging.Target? in
            guard let destination = destinations[assistant.id] else { return nil }
            func makeTarget(_ token: String) -> SharedStaging.Target {
                SharedStaging.Target(assistant: assistant.id, name: destination.name, token: token,
                                     computer: destination.computer, binding: destination.binding)
            }
            if let pending = owed[assistant.id] {
                let key = places[assistant.id] ?? ""
                let chosen = pending.token.isEmpty || pending.chat != key ? nil : pending.token
                let token = chosen ?? newToken()
                if chosen == nil {
                    owed[assistant.id] = OwedToken(token: token, chat: key)
                    saveOwed(owed)
                }
                return makeTarget(token)
            }
            let same = old?.places[assistant.id] == places[assistant.id]
            let token = same ? old?.targets.first { $0.assistant == assistant.id }?.token : nil
            return makeTarget(token ?? newToken())
        }
        let next = SharedStaging.Targets(targets: targets, places: places)
        guard targets.count == connected.count, next.complete else { return false }
        if next != old {
            do { try SharedStaging.writeTargets(next, root: root) } catch {}
        }
        // Read back: what is on the disk is what the extension stages by.
        let verified = SharedStaging.readTargets(root: root) == next
        // A deletion is taken as seen only once its new token is on the disk:
        // until then it is a deletion still, at the next look too (and, owed,
        // at the next launch).
        guard verified else { return false }
        do { try SharedStaging.resumeChoices(root: root) } catch { return false }
        published = true
        for assistant in connected { seenDeletions[assistant.id] = store.deletions(of: assistant.id) }
        settleRotations(Set(connected.map(\.id)).intersection(owed.keys))
        // Whatever was staged for a chat that is not one of these now goes
        // (only with the targets verified: an entry is never judged against
        // targets that are not what is on the disk).
        let live = Set(targets.map { $0.assistant + "|" + $0.token })
        for (entry, folder) in SharedStaging.entries(root: root) where !live.contains(entry.assistant + "|" + entry.token) {
            SharedStaging.remove(folder)
        }
        SharedStaging.sweep(root: root, taken: takenEntries())
        // A taken entry's note goes once its folder is gone.
        let staged = SharedStaging.stagedFolder(root: root)
        for id in takenEntries() where !FileManager.default.fileExists(atPath: staged.appendingPathComponent(id).path)
            && !FileManager.default.fileExists(atPath: staged.appendingPathComponent(".taking-" + id).path) {
            setTaken(id, false)
        }
        return true
    }

    /// The count of local deletions last seen of each assistant, in this run.
    private static var seenDeletions: [String: Int] = [:]
    /// Tests only: a new run.
    static func forgetSeenDeletionsForTesting() { seenDeletions = [:] }

    // MARK: Deletions owed a new token (Codex round 2, finding 1)

    /// Where the deletions whose new token is not on the disk yet are kept:
    /// the app's own preferences (not the App Group's container, which may be
    /// the very thing that cannot be written). Tests: their own suite.
    nonisolated(unsafe) static var owedDefaults: UserDefaults = .standard
    nonisolated static let owedKey = "shareRotationsOwed"

    /// "Delete this chat" was asked for this assistant: its next targets get a
    /// new token, whatever happens before (a failed write, a restart). A
    /// deletion after another one still owed asks for yet another token.
    nonisolated static func noteDeletion(of id: String) {
        var owed = owedTokens()
        owed[id] = OwedToken(token: "", chat: "")
        saveOwed(owed)
    }

    /// The new token chosen for an owed rotation ("" not yet), and the chat it
    /// was chosen for (`AppStore.chatKey`).
    struct OwedToken: Equatable {
        var token: String
        var chat: String
    }

    /// Each owed assistant, with its new token. Stored as `[assistant: "token\tchat"]`;
    /// (Codex round 4) the earlier form, a list of assistants (an install of the
    /// round before), is read as assistants owed a token not chosen yet.
    nonisolated static func owedTokens() -> [String: OwedToken] {
        if let stored = owedDefaults.dictionary(forKey: owedKey) as? [String: String] {
            return stored.mapValues { value in
                let parts = value.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                return OwedToken(token: parts.first ?? "", chat: parts.count > 1 ? parts[1] : "")
            }
        }
        if let legacy = owedDefaults.stringArray(forKey: owedKey) {
            return Dictionary(legacy.map { ($0, OwedToken(token: "", chat: "")) }, uniquingKeysWith: { first, _ in first })
        }
        return [:]
    }

    nonisolated static func saveOwed(_ owed: [String: OwedToken]) {
        owedDefaults.set(owed.mapValues { $0.token + "\t" + $0.chat }, forKey: owedKey)
    }

    nonisolated static func owedRotations() -> Set<String> { Set(owedTokens().keys) }

    private static func settleRotations(_ done: Set<String>) {
        guard !done.isEmpty else { return }
        var owed = owedTokens()
        for id in done { owed[id] = nil }
        saveOwed(owed)
    }

    // MARK: Entries taken whose folder could not be removed (Codex round 3)

    nonisolated static let takenKey = "shareEntriesTaken"

    /// Entries whose items reached the composer and whose folder may still be
    /// there (its removal failed): never offered again.
    nonisolated static func takenEntries() -> Set<String> { Set(owedDefaults.stringArray(forKey: takenKey) ?? []) }

    private nonisolated static func setTaken(_ id: String, _ taken: Bool) {
        var all = takenEntries()
        if taken { all.insert(id) } else { all.remove(id) }
        owedDefaults.set(all.sorted(), forKey: takenKey)
    }

    // MARK: Voice notes of a chat that was left

    /// Keeps a voice note for the chat it was recorded in, staged like a
    /// shared file. Unlike one, it stays staged after it is in the composer,
    /// until the chat has it or it is taken out (`release`): so it outlives a
    /// restart, also one right after Send.
    /// False: it could not be stored (the composer alone has it).
    @discardableResult
    static func keep(_ note: PickedFile, for chat: AssistantTarget, store: AppStore, root: URL?) -> Bool {
        publishTargets(store: store, root: root)
        let id = chat.assistant
        guard let root, let key = store.chatKey(of: id), !owedRotations().contains(id),
              let targets = SharedStaging.readTargets(root: root), targets.places[id] == key,
              let target = targets.targets.first(where: { $0.assistant == id }),
              var draft = try? SharedStaging.begin(root: root, id: note.id) else { return false }
        do {
            try draft.add(data: note.data, name: note.name, kind: .voice, type: nil)
            try SharedStaging.commit(draft, for: target, chatKey: key)
            return true
        } catch {
            SharedStaging.abandon(draft)
            return false
        }
    }

    /// A kept voice note is in the chat, or was taken out of its composer.
    nonisolated static func release(_ id: UUID, root: URL?) {
        guard let root else { return }
        let folder = SharedStaging.stagedFolder(root: root).appendingPathComponent(id.uuidString, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        setTaken(id.uuidString, true)
        SharedStaging.remove(folder)
        if !FileManager.default.fileExists(atPath: folder.path) { setTaken(id.uuidString, false) }
    }

    /// Shows a kept voice note in the composer of its chat, once, and not
    /// while it is being sent.
    private static func show(_ entry: SharedStaging.Entry, _ item: SharedStaging.Item, in folder: URL, store: AppStore) {
        let files = store.composer.files
        guard let id = UUID(uuidString: entry.id), !files.contains(where: { $0.id == id }), !store.filesLeaving.contains(id),
              files.count < PickedFile.maximumCount,
              let data = try? Data(contentsOf: folder.appendingPathComponent(item.file)) else { return }
        store.attach(PickedFile(id: id, data: data, name: item.name, mime: VoicePolicy.mimeType, kind: .voice))
    }

    /// What `takeIn` did.
    struct Report: Equatable {
        var files = 0
        var texts = 0
        /// Files not added: the composer was full (ten files).
        var notAdded = 0
        /// Plain files refused: over 50 MB or unreadable.
        var refused = 0
    }

    /// The chat something was shared to since the user last chose a chat, when
    /// it is not the one on the screen: opened, it shows what waits there. A
    /// chat chosen after sharing (also by tapping an alert) stays.
    static func waitingChat(store: AppStore, root: URL?, now: Date = Date()) -> AssistantTarget? {
        guard let root, store.isLive, publishTargets(store: store, root: root),
              let targets = SharedStaging.readTargets(root: root) else { return nil }
        let chosen = store.lastNavigation.map { now.addingTimeInterval(-($0.duration(to: .now) / .seconds(1))) }
        let taken = takenEntries()
        let newest = SharedStaging.entries(root: root).map { $0.entry }.last { entry in
            entry.items.first?.kind != .voice && !taken.contains(entry.id)
        }
        guard let newest, newest.assistant != store.currentID, newest.created > chosen ?? .distantPast,
              targets.targets.contains(where: { $0.assistant == newest.assistant && $0.token == newest.token }) else { return nil }
        return store.captureChat(newest.assistant)
    }

    /// Takes every entry staged for the chat on the screen into its composer
    /// and deletes it. The other assistants' entries wait for their chat.
    ///
    /// (Codex round 1, finding 2) Only when the targets on the disk were just
    /// read back equal to the chat of this moment (`publishTargets`), and the
    /// entry's token is that chat's. Each entry is first claimed (its folder
    /// renamed to `.taking-<id>`): one that cannot be claimed is not taken at
    /// all (nothing of it reaches the composer twice, or from a folder that
    /// cannot be changed). A claimed folder is deleted when its items are in
    /// the composer; one left by an app ended in between is swept.
    @discardableResult
    static func takeIn(store: AppStore, root: URL?) -> Report {
        var report = Report()
        guard let root, store.isLive, store.stateKnown, let current = store.current, !current.state.isDisconnected,
              let key = store.chatKey(of: current.id) else { return report }
        guard publishTargets(store: store, root: root) else { return report }
        guard let targets = SharedStaging.readTargets(root: root), targets.places[current.id] == key,
              targets.complete, let target = targets.targets.first(where: { $0.assistant == current.id }),
              let chat = current.chatTarget, store.standsInChat(chat),
              let destination = verifiedDestinations(store: store, places: targets.places, published: targets)?[current.id],
              destination.binding == target.binding else { return report }
        let taken = takenEntries()
        for (entry, folder) in SharedStaging.entries(root: root) where entry.assistant == current.id && entry.token == target.token {
            guard entry.matches(chatKey: key, target: target), store.standsInChat(chat) else { continue }
            // Taken already, its folder not removed then: removed now, never taken again.
            if taken.contains(entry.id) {
                SharedStaging.remove(folder)
                if !FileManager.default.fileExists(atPath: folder.path) { setTaken(entry.id, false) }
                continue
            }
            if let item = entry.items.first, item.kind == .voice {
                show(entry, item, in: folder, store: store)
                continue
            }
            guard let claimed = SharedStaging.claim(folder, id: entry.id) else { continue }
            for item in entry.items {
                // A synchronous composer callback can invalidate the route.
                // Leave the claim for recovery with the unconsumed items.
                guard store.stateKnown, store.standsInChat(chat) else { return report }
                let url = claimed.appendingPathComponent(item.file)
                // (Codex round 2) an entry offered again after an app ended
                // while taking it in: what was moved out then is not there.
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let type = item.type.flatMap(UTType.init)
                switch add(fileAt: url, name: item.name, kind: item.kind, type: type, store: store) {
                case .added: report.files += 1
                case .full: report.notAdded += 1
                case .refused: report.refused += 1
                }
            }
            let text = entry.texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !text.isEmpty {
                guard store.stateKnown, store.standsInChat(chat),
                      let typed = store.composer(for: chat)?.text else { return report }
                let joined = text.joined(separator: "\n")
                store.compose(typed.isEmpty ? joined : typed + "\n" + joined, for: chat)
                report.texts += text.count
            }
            // (Codex round 3) taken: noted before the folder goes, so that a
            // folder that cannot be removed is never offered again; the note
            // goes with the folder.
            setTaken(entry.id, true)
            SharedStaging.remove(claimed)
            if !FileManager.default.fileExists(atPath: claimed.path) { setTaken(entry.id, false) }
        }
        return report
    }

    enum Added: Equatable { case added, full, refused }

    /// One file into the composer of the chat on the screen (`store`), as the
    /// + button would add it. The file at `url` is moved or read now: the
    /// caller may delete its folder when this returns.
    static func add(fileAt url: URL, name: String, kind: SharedStaging.Kind, type: UTType?, store: AppStore) -> Added {
        let origin = store.composerPlace
        guard store.composer.files.count + store.media.items(in: origin).count < PickedFile.maximumCount else { return .full }
        switch kind {
        case .photo:
            // Into the media folder (swept at every launch), then read by
            // the queue's job and deleted, as a photo of the library is.
            guard let scratch = try? MediaScratch.newFile(url.pathExtension.isEmpty ? "img" : url.pathExtension),
                  (try? FileManager.default.moveItem(at: url, to: scratch)) != nil else { return .refused }
            let begun = store.prepare(name: name, kind: .photo, origin: origin) { _ in
                defer { try? FileManager.default.removeItem(at: scratch) }
                guard let data = try? Data(contentsOf: scratch, options: .mappedIfSafe) else { return .failure(.unreadable) }
                return PhotoCompression.prepare(data, name: name, type: type)
            }
            if !begun { try? FileManager.default.removeItem(at: scratch) }
            return begun ? .added : .full
        case .video:
            guard let scratch = try? MediaScratch.newFile(url.pathExtension.isEmpty ? "mov" : url.pathExtension),
                  (try? FileManager.default.moveItem(at: url, to: scratch)) != nil else { return .refused }
            let begun = store.prepare(name: name, kind: .video, origin: origin) { progress in
                // `prepare(movie:)` deletes the file it was given.
                await VideoCompression.prepare(movie: scratch, name: name, type: type, progress: progress)
            }
            if !begun { try? FileManager.default.removeItem(at: scratch) }
            return begun ? .added : .full
        case .file:
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size > 0, size <= PickedFile.maximumBytes,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= PickedFile.maximumBytes else { return .refused }
            let mime = type?.preferredMIMEType ?? UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
            store.attach(PickedFile(data: Data(data), name: name, mime: mime, kind: .file))
            return .added
        case .voice:
            return .refused // Never shared: shown by `show`.
        }
    }

    /// The kind a file is staged as, by its type: an image or a video is
    /// compressed by the composer's rule; anything else is a plain file.
    nonisolated static func kind(of type: UTType?) -> SharedStaging.Kind {
        guard let type else { return .file }
        if type.conforms(to: .movie) || type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio) { return .video }
        if type.conforms(to: .image) { return .photo }
        return .file
    }

    /// Its computer's list is here and doesn't have this assistant any more.
    /// An older list proves nothing: the assistant can be newer.
    private static func removed(_ target: AssistantTarget, in store: AppStore) -> Bool {
        let context = store.aiReport(for: target)?.picker?.context
        let saved = store.saved(for: target)
        guard let computer = context?.computer.hex ?? saved?.computer, computer != target.assistant,
              let identity = context?.target ?? saved?.identity, let main = store.captureChat(computer),
              let list = store.aiReport(for: main)?.directory else { return false }
        return !list.entries.contains { $0.identity.id == identity.id && $0.identity.generation == identity.generation }
    }

    /// One presentation. Pair the chooser's opaque handles with the exact
    /// ordered input used to construct it. Never look up a row by its label.
    ///
    /// Two questions, not one. Until the tap: is this still what the person
    /// sees (`resolve`)? From the tap on: is the chosen chat still the same
    /// (`standing`)? A connection that comes back answers in several steps
    /// (the pairing's number, the list, the AI choices). What isn't known
    /// yet, or not any more, is no change to either.
    @MainActor
    final class OpenOffer {
        /// `unknown`: the chat can't be read just now. The file waits for it.
        enum Standing: Equatable { case here(AssistantTarget), unknown, changed }

        private weak var owner: AppStore?
        private let root: URL
        private let rows: [TargetsKey.Row]
        private let list: SharedStaging.Targets
        private let chooser: SharedStaging.Chooser
        private let routes: [UUID: AssistantTarget]
        /// The number each pairing had when it was first known.
        private var pairings: [String: Int64]
        let automatic: SharedStaging.Choice?
        var choices: [SharedStaging.Choice] { chooser.choices }

        init?(store: AppStore, root: URL?) {
            guard let root, store.isLive, store.stateKnown,
                  case .value(let list) = SharedStaging.offeredTargets(root: root),
                  let chooser = SharedStaging.Chooser(list, unnamed: L("Separate connection")),
                  let destinations = ShareIntake.verifiedDestinations(store: store, places: list.places, published: list) else { return nil }
            let rows = TargetsKey(store).rows
            guard rows.count == list.targets.count,
                  rows.allSatisfy({ $0.eligible && !$0.deleting && !$0.discovering }),
                  Set(rows.map(\.id)).isDisjoint(with: ShareIntake.owedRotations()) else { return nil }
            // An independently paired extra can stand alone. Once its
            // main is here, a picker cannot override a missing membership.
            for row in rows {
                if let computer = row.pickerComputer, computer != row.id,
                   let main = rows.first(where: { $0.id == computer }),
                   !main.members.contains(where: { $0.identity == row.pickerMember }) { return nil }
            }
            var routes: [UUID: AssistantTarget] = [:]
            for (choice, target) in zip(chooser.choices, list.targets) {
                let id = target.assistant
                guard let row = rows.first(where: { $0.id == id }),
                      let chat = row.current, chat == row.published, chat.chat?.isEmpty == false,
                      row.chatKey == list.places[id], let destination = destinations[id],
                      destination.name == target.name, destination.computer == target.computer,
                      destination.binding == target.binding else { return nil }
                routes[choice.id] = chat
            }
            self.owner = store
            self.root = root
            self.rows = rows
            self.list = list
            self.chooser = chooser
            self.routes = routes
            pairings = rows.reduce(into: [:]) { $0[$1.id] = $1.epoch }
            // A directory can include other assistants still awaiting a
            // link. A main's picker can also arrive before its directory.
            let incomplete = rows.contains {
                $0.members.count > 1 || ($0.pickerComputer == $0.id && $0.directoryKey == nil)
            }
            automatic = incomplete ? nil : chooser.automatic
        }

        private func samePairing(_ row: TargetsKey.Row) -> Bool {
            guard let number = row.epoch else { return true }
            if let first = pairings[row.id] { return first == number }
            pairings[row.id] = number
            return true
        }

        /// Every row still says the same and leads to the same chat.
        private func shown(in store: AppStore) -> Bool {
            let now = TargetsKey(store).rows
            guard now.map(\.id) == rows.map(\.id), now.allSatisfy({ samePairing($0) }),
                  Set(now.map(\.id)).isDisjoint(with: ShareIntake.owedRotations()),
                  zip(rows, now).allSatisfy({ row, fresh in
                      fresh.eligible && !fresh.deleting && fresh.current == row.current && fresh.published == row.current
                          && fresh.chatKey == row.chatKey && fresh.generation == row.generation
                  }),
                  case .value(let file) = SharedStaging.offeredTargets(root: root),
                  file.places == list.places, file.targets.count == list.targets.count,
                  let destinations = ShareIntake.verifiedDestinations(store: store, places: list.places, published: list) else { return false }
            return list.targets.allSatisfy { target in
                let id = target.assistant
                guard let published = file.targets.first(where: { $0.assistant == id }), published.token == target.token,
                      let destination = destinations[id] else { return false }
                func same(_ name: String, _ computer: String?, _ binding: UUID?) -> Bool {
                    name == target.name && computer == target.computer && (target.binding == nil || binding == target.binding)
                }
                return same(published.name, published.computer, published.binding)
                    && same(destination.name, destination.computer, destination.binding)
            }
        }

        /// Until the tap, and for it.
        func resolve(_ choice: SharedStaging.Choice, in store: AppStore) -> AssistantTarget? {
            guard owner === store, store.isLive, store.stateKnown, let chat = routes[choice.id], shown(in: store),
                  store.composer(for: chat) != nil else { return nil }
            return chat
        }

        /// From the tap on only the chosen chat counts, whatever becomes of
        /// the others.
        func standing(of choice: SharedStaging.Choice, in store: AppStore) -> Standing {
            guard owner === store, store.isLive, let chosen = routes[choice.id],
                  let row = rows.first(where: { $0.id == chosen.assistant }),
                  let target = list.targets.first(where: { $0.assistant == row.id }),
                  !ShareIntake.owedRotations().contains(row.id) else { return .changed }
            guard let now = TargetsKey(store).rows.first(where: { $0.id == row.id }), now.eligible,
                  let chat = now.current else {
                return (store.scannerRouter?.mayHold(row.id) ?? !store.stateKnown) ? .unknown : .changed
            }
            // Not `place`: a chat that couldn't be read for a moment comes
            // back under another one.
            guard chat.pairing == chosen.pairing, chat.chat == chosen.chat, now.chatKey == row.chatKey,
                  now.generation == row.generation, samePairing(now),
                  !ShareIntake.removed(chat, in: store) else { return .changed }
            guard case .value(let file) = SharedStaging.loadTargets(root: root), file.complete else { return .unknown }
            guard file.places[row.id] == row.chatKey,
                  file.targets.contains(where: { $0.assistant == row.id && $0.token == target.token }) else { return .changed }
            return .here(chat)
        }
    }

    /// Keep the presentation and its exact selection through provider I/O
    /// and media work. A foreground switch never changes either one.
    struct OpenSelection {
        let offer: OpenOffer
        let choice: SharedStaging.Choice
    }

    /// `waiting`: nothing was done. The chat can't take it just now, and is
    /// asked again.
    enum OpenResult: Equatable { case added, full, refused, stale, waiting }

    static func withRoom(for selection: OpenSelection, store: AppStore,
                         add: (String) -> OpenResult) -> OpenResult {
        let target: AssistantTarget
        switch selection.offer.standing(of: selection.choice, in: store) {
        case .here(let chat): target = chat
        case .unknown: return .waiting
        case .changed: return .stale
        }
        guard let place = target.place, let draft = store.composer(for: target) else { return .stale }
        guard !draft.recording, store.voiceOrigin == nil, store.pairing == nil,
              store.scannerConsent?.active == nil else { return .waiting }
        guard draft.files.count + store.media.items(in: place).count < PickedFile.maximumCount else { return .full }
        return add(place)
    }

    static func deliver(_ file: PickedFile, to selection: OpenSelection, store: AppStore) -> OpenResult {
        guard !file.data.isEmpty, file.data.count <= PickedFile.maximumBytes else { return .refused }
        return withRoom(for: selection, store: store) { place in
            store.attachPrepared(file, place: place) ? .added : .stale
        }
    }

    static func open(_ file: OpenFile, to selection: OpenSelection, store: AppStore,
                     ready: @escaping @MainActor (PickedFile) -> Void) -> OpenResult {
        if file.kind == .file {
            guard let document = file.document() else { return .refused }
            return deliver(document, to: selection, store: store)
        }
        return withRoom(for: selection, store: store) { place in
            // Like AppStore.prepare, with the extra share-token check on
            // delivery. Keep tray cancellation, progress and media refusals.
            store.media.begin(name: file.name, kind: file.kind == .photo ? .photo : .video, place: place,
                              work: { progress in await file.compress(progress) },
                              deliver: { result, _ in ready(result) })
            return .added
        }
    }
}
