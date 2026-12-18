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
    /// Nothing is written or deleted before the link has read its storage, nor
    /// while it cannot, nor while a connected assistant's chat is not known:
    /// that is not a change of chat.
    @discardableResult
    static func publishTargets(store: AppStore, root: URL?, newToken: () -> String = { UUID().uuidString }) -> Bool {
        guard let root else { return false }
        guard store.isLive, store.stateKnown else { return false }
        let connected = store.assistants.filter { !$0.state.isDisconnected }
        var places: [String: String] = [:]
        for assistant in connected {
            guard let key = store.chatKey(of: assistant.id) else { return false }
            places[assistant.id] = key
        }
        // (Codex round 2) a file that is there and cannot be read concludes
        // nothing: neither a new token nor a deletion.
        let old: SharedStaging.Targets?
        switch SharedStaging.loadTargets(root: root) {
        case .unreadable: return false
        case .missing: old = nil
        case .value(let targets): old = targets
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
        let targets = connected.map { assistant -> SharedStaging.Target in
            if let pending = owed[assistant.id] {
                let key = places[assistant.id] ?? ""
                let chosen = pending.token.isEmpty || pending.chat != key ? nil : pending.token
                let token = chosen ?? newToken()
                if chosen == nil {
                    owed[assistant.id] = OwedToken(token: token, chat: key)
                    saveOwed(owed)
                }
                return SharedStaging.Target(assistant: assistant.id, name: assistant.name, token: token)
            }
            let same = old?.places[assistant.id] == places[assistant.id]
            let token = same ? old?.targets.first { $0.assistant == assistant.id }?.token : nil
            return SharedStaging.Target(assistant: assistant.id, name: assistant.name, token: token ?? newToken())
        }
        let next = SharedStaging.Targets(targets: targets, places: places)
        if next != old {
            do { try SharedStaging.writeTargets(next, root: root) } catch {}
        }
        // Read back: what is on the disk is what the extension stages by.
        let verified = SharedStaging.readTargets(root: root) == next
        // A deletion is taken as seen only once its new token is on the disk:
        // until then it is a deletion still, at the next look too (and, owed,
        // at the next launch).
        guard verified else { return false }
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

    private static func setTaken(_ id: String, _ taken: Bool) {
        var all = takenEntries()
        if taken { all.insert(id) } else { all.remove(id) }
        owedDefaults.set(all.sorted(), forKey: takenKey)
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
              let target = targets.targets.first(where: { $0.assistant == current.id }) else { return report }
        let taken = takenEntries()
        for (entry, folder) in SharedStaging.entries(root: root) where entry.assistant == current.id && entry.token == target.token {
            // Taken already, its folder not removed then: removed now, never taken again.
            if taken.contains(entry.id) {
                SharedStaging.remove(folder)
                if !FileManager.default.fileExists(atPath: folder.path) { setTaken(entry.id, false) }
                continue
            }
            guard let claimed = SharedStaging.claim(folder, id: entry.id) else { continue }
            for item in entry.items {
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
                let joined = text.joined(separator: "\n")
                let typed = store.composerText
                store.composerText = typed.isEmpty ? joined : typed + "\n" + joined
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

    /// (Open in Briglia) a file another app handed to the app: added to the
    /// composer of the chat on the screen, then the app's copy is deleted.
    static func open(fileAt url: URL, store: AppStore) -> Added {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
        let kind = kind(of: type)
        // A file of the app's own Inbox is the app's to move; any other is
        // copied first (it is the other app's, or opened in place).
        let ownInbox = url.standardizedFileURL.path.contains("/Documents/Inbox/")
        let source: URL
        if ownInbox || kind == .file {
            source = url
        } else {
            guard let copy = try? MediaScratch.newFile(url.pathExtension.isEmpty ? "bin" : url.pathExtension),
                  (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return .refused }
            source = copy
        }
        let added = add(fileAt: source, name: SharedStaging.cleanName(url.lastPathComponent), kind: kind, type: type, store: store)
        if ownInbox { try? FileManager.default.removeItem(at: url) }
        return added
    }
}
