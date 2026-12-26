import CryptoKit
import Foundation

/// (Build 5) **"Add to
/// Briglia".** What the user shares to Briglia from another app (photos,
/// videos, files, links, text) is put into Briglia's composer, never sent: the
/// user adds a text or a voice note and presses Send.
///
/// The share extension cannot reach the app's own storage, its keys or its
/// relays (it has none of them, by design). It copies the items into the App
/// Group container shared with the app, as one **staged entry**; the app takes
/// each entry into the composer of the chat it was staged for, the next time
/// it is in front, and deletes it.
///
/// Layout, in the App Group container:
///
///     Briglia/targets.json             the app's: where items may be staged
///     Briglia/targets.pending          no verified list available just now
///     Briglia/Staged/<id>/entry.json   one entry: written LAST (the commit)
///     Briglia/Staged/<id>/item-<n>     its files, copied before entry.json
///     Briglia/Staged/.work-<id>/       an entry being written (never read)
///
/// An entry is written into a `.work-` folder (the files first, then
/// `entry.json`), then the folder is renamed to its id: the rename is the
/// commit, and an entry without its manifest is never read. A `.work-` folder
/// older than `abandonedAfter` is what an extension that was ended mid-copy
/// left; the app removes it.
///
/// **Which chat.** The app writes `targets.json` with, for each assistant it
/// is paired with, a random `token` that is replaced whenever the chat behind
/// it changes (another pairing, a wipe by the computer, the chat deleted on
/// the phone, the pairing ended). An entry carries the token it was staged
/// for, and the app takes only an entry whose token is the current one:
/// every other entry is deleted, never taken (`ShareIntake`). So what was
/// staged for a chat that is gone never reaches the chat that came after.
enum SharedStaging {
    /// The App Group (registered for the team: the account step).
    static let group = "group.com.permaevidence.briglia"
    /// Posted (Darwin notification) by the extension after a commit: an app
    /// that is running in front takes the entry at once.
    static let stagedNotification = "com.permaevidence.briglia.staged"
    /// At most this many files in one message (the composer's limit).
    static let maximumFiles = 10
    /// A plain file larger than this is refused in the sheet (the
    /// transport's limit; photos and videos are compressed by the app).
    static let maximumFileBytes = 50_000_000
    /// The text of one entry (links and shared text), at most. (Codex round
    /// 1) longer text is shortened to this, and the sheet says so
    /// (`textIsShortened`).
    static let maximumTextBytes = 64_000

    /// (Codex round 2) the longest beginning of `text` of at most `bytes` UTF-8
    /// bytes, cut between characters' scalars (never inside one).
    static func prefix(_ text: String, bytes: Int) -> String {
        var used = 0
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            guard used + size <= bytes else { break }
            used += size
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Whether `texts` would be shortened by `commit`.
    static func textIsShortened(_ texts: [String]) -> Bool {
        texts.joined(separator: "\n").utf8.count > maximumTextBytes
    }
    /// An unfinished entry older than this is abandoned.
    static let abandonedAfter: TimeInterval = 3_600

    /// Test only: another root than the App Group's container.
    nonisolated(unsafe) static var rootOverride: URL?

    /// `Briglia/` in the App Group's container; nil when the container is not
    /// there (a build without the App Group entitlement).
    static func root() -> URL? {
        if let rootOverride { return rootOverride }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("Briglia", isDirectory: true)
    }

    // MARK: Where items may go

    struct Target: Codable, Equatable, Sendable {
        /// The assistant's existing link identity.
        var assistant: String
        var name: String
        /// Replaced whenever the chat behind it changes.
        var token: String
        /// Display only, including the panel's hints for repeated names.
        var computer: String?
        /// Opaque comparison value for a verified computer membership.
        var binding: UUID?
    }

    struct Targets: Codable, Equatable, Sendable {
        var targets: [Target]
        /// Durable AppStore.chatKey, never the in-process composer place.
        var places: [String: String]

        /// Never filter a corrupt or partial list down to a single choice.
        var complete: Bool {
            guard targets.count == places.count,
                  Set(targets.map(\.assistant)).count == targets.count else { return false }
            return targets.allSatisfy { target in
                let id = target.assistant
                guard !id.isEmpty, !id.contains("|"), !target.token.isEmpty,
                      let key = places[id], key.hasPrefix(id + "|") else { return false }
                return key.utf8.count > id.utf8.count + 1
            }
        }
    }

    /// Keep a failed publication separate from the last good tokens. In
    /// particular, an old single target cannot authorize automatic staging
    /// while the app knows another slot is still loading.
    static func pauseChoices(root: URL) {
        guard (try? choicesPaused(root: root)) == false else { return }
        try? Data().write(to: root.appendingPathComponent("targets.pending"), options: .atomic)
    }

    private static func choicesPaused(root: URL) throws -> Bool {
        let url = root.appendingPathComponent("targets.pending")
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue == 0 else { throw CocoaError(.fileReadCorruptFile) }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    static func resumeChoices(root: URL) throws {
        if try choicesPaused(root: root) {
            try FileManager.default.removeItem(at: root.appendingPathComponent("targets.pending"))
        }
    }

    static func offeredTargets(root: URL) -> TargetsFile {
        guard (try? choicesPaused(root: root)) == false else { return .unreadable }
        let file = loadTargets(root: root)
        guard case .value(let list) = file else { return file }
        // A writable Staged subfolder alone is insufficient. The app must
        // also be able to replace or suspend the list in its parent.
        guard list.complete, FileManager.default.isWritableFile(atPath: root.path),
              (try? choicesPaused(root: root)) == false else { return .unreadable }
        return file
    }

    /// The view only receives display strings and a handle scoped to one
    /// presentation. Names, including the numbered hints, are never addresses.
    struct Choice: Identifiable, Equatable, Sendable {
        let id = UUID()
        let name: String
        let computer: String
    }

    final class Chooser {
        let choices: [Choice]
        private let places: [String: String]
        private let routes: [UUID: Target]
        private(set) var cancelled = false

        init?(_ list: Targets, unnamed: String) {
            guard list.complete, !list.targets.isEmpty else { return nil }
            places = list.places
            var routes: [UUID: Target] = [:]
            // Legacy files lack headings. Give each unnamed link its own
            // hint, stable under reordering just like AssistantPanel.
            let unnamedIDs = list.targets.filter { ($0.computer ?? "").isEmpty }.map(\.assistant).sorted()
            var used = Set<[String]>()
            var labels: [String: Choice] = [:]
            for target in list.targets.sorted(by: { $0.assistant < $1.assistant }) {
                let trimmed = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmed.isEmpty ? "Briglia" : trimmed
                var heading = target.computer ?? ""
                if let index = unnamedIDs.firstIndex(of: target.assistant) {
                    heading = unnamedIDs.count > 1 ? "\(unnamed) · \(index + 1)" : unnamed
                }
                // Also handle a literal name that already includes a suffix.
                var computer = heading
                var number = 1
                while !used.insert([name.lowercased(), computer.lowercased()]).inserted {
                    number += 1
                    computer = "\(heading) · \(number)"
                }
                let choice = Choice(name: name, computer: computer)
                labels[target.assistant] = choice
                routes[choice.id] = target
            }
            let rows = list.targets.compactMap { labels[$0.assistant] }
            guard rows.count == list.targets.count else { return nil }
            choices = rows
            self.routes = routes
        }

        var automatic: Choice? { !cancelled && choices.count == 1 ? choices.first : nil }

        func cancel() { cancelled = true }

        func accepts(_ choice: Choice, root: URL) -> Bool {
            guard !cancelled, choices.contains(choice), let target = routes[choice.id],
                  case .value(let current) = SharedStaging.offeredTargets(root: root),
                  current.places == places, current.targets.contains(target) else { return false }
            return routes.values.allSatisfy { current.targets.contains($0) }
        }

        /// A cancelled or stale tap cannot fall through to the remaining row.
        /// Check again after item providers have finished copying.
        func commit(_ draft: Draft, selection: Choice) throws -> Bool {
            guard accepts(selection, root: draft.root),
                  let target = routes[selection.id], let key = places[target.assistant] else {
                SharedStaging.abandon(draft)
                return false
            }
            try SharedStaging.commit(draft, for: target, chatKey: key)
            return true
        }
    }

    static func readTargets(root: URL) -> Targets? {
        guard case .value(let targets) = loadTargets(root: root) else { return nil }
        return targets
    }

    /// (Build 5, Codex round 2) what `targets.json` is: absent (a first
    /// launch), read, or there and not readable (nothing may be concluded).
    enum TargetsFile: Equatable { case missing, value(Targets), unreadable }

    static func loadTargets(root: URL) -> TargetsFile {
        let url = root.appendingPathComponent("targets.json")
        do {
            let data = try Data(contentsOf: url)
            guard let targets = try? JSONDecoder().decode(Targets.self, from: data) else { return .unreadable }
            return .value(targets)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
    }

    /// Atomic (a temporary file, then a rename).
    static func writeTargets(_ targets: Targets, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(targets)
        try data.write(to: root.appendingPathComponent("targets.json"), options: .atomic)
    }

    // MARK: Entries

    /// `voice`: the app's own, a voice note whose chat was left while it was
    /// being recorded (`ShareIntake.keep`). The share sheet never stages one.
    enum Kind: String, Codable, Sendable { case photo, video, file, voice }

    struct Item: Codable, Equatable, Sendable {
        /// The file's name inside the entry's folder.
        var file: String
        /// The name it is shown and sent with.
        var name: String
        var kind: Kind
        /// Its type (a UTType identifier), when known.
        var type: String?
    }

    struct Entry: Codable, Equatable, Sendable {
        var id: String
        var created: Date
        var assistant: String
        var token: String
        var items: [Item]
        /// Links and text shared, in order: they go into the composer's text.
        var texts: [String]
        var chatDigest: Data?
        var binding: UUID?

        /// Older manifests rely on the original assistant/token checks.
        func matches(chatKey: String, target: Target) -> Bool {
            if let binding, binding != target.binding { return false }
            if let chatDigest, chatDigest != SharedStaging.digest(chatKey) { return false }
            return true
        }
    }

    private static func digest(_ key: String) -> Data {
        Data(SHA256.hash(data: Data(key.utf8)))
    }

    static func stagedFolder(root: URL) -> URL { root.appendingPathComponent("Staged", isDirectory: true) }

    /// An entry being written: its files are copied into `folder`, then
    /// `commit` writes the manifest and makes it an entry.
    struct Draft {
        let id: String
        let folder: URL
        let root: URL
        fileprivate(set) var items: [Item] = []
        var texts: [String] = []

        /// Copies a file into the entry (a streaming copy, never read into
        /// memory). Throws when the copy fails.
        mutating func add(copyOf url: URL, name: String, kind: Kind, type: String?) throws {
            let file = "item-\(items.count)"
            try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(file))
            items.append(Item(file: file, name: SharedStaging.cleanName(name), kind: kind, type: type))
        }

        /// A file already copied into `folder` under `file` (the extension's
        /// loader copies inside the system's callback).
        mutating func record(file: String, name: String, kind: Kind, type: String?) {
            items.append(Item(file: file, name: SharedStaging.cleanName(name), kind: kind, type: type))
        }

        /// Writes bytes already in memory (a provider that gives only data).
        mutating func add(data: Data, name: String, kind: Kind, type: String?) throws {
            let file = "item-\(items.count)"
            try data.write(to: folder.appendingPathComponent(file))
            items.append(Item(file: file, name: SharedStaging.cleanName(name), kind: kind, type: type))
        }
    }

    static func begin(root: URL, id: UUID = UUID()) throws -> Draft {
        let id = id.uuidString
        let folder = stagedFolder(root: root).appendingPathComponent(".work-" + id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return Draft(id: id, folder: folder, root: root)
    }

    /// The manifest, last, then the rename that makes it an entry.
    static func commit(_ draft: Draft, for target: Target, now: Date = Date(), chatKey: String? = nil) throws {
        let text = draft.texts.joined(separator: "\n")
        let entry = Entry(
            id: draft.id, created: now, assistant: target.assistant, token: target.token, items: draft.items,
            texts: text.utf8.count > maximumTextBytes ? [prefix(text, bytes: maximumTextBytes)] : draft.texts,
            chatDigest: chatKey.map(digest), binding: target.binding)
        let data = try JSONEncoder().encode(entry)
        try data.write(to: draft.folder.appendingPathComponent("entry.json"), options: .atomic)
        try FileManager.default.moveItem(at: draft.folder, to: stagedFolder(root: draft.root).appendingPathComponent(draft.id, isDirectory: true))
    }

    /// Gives up an entry being written.
    static func abandon(_ draft: Draft) {
        try? FileManager.default.removeItem(at: draft.folder)
    }

    /// Committed entries, oldest first. A folder without a readable manifest
    /// is not an entry (it is removed by `sweep`).
    static func entries(root: URL) -> [(entry: Entry, folder: URL)] {
        let staged = stagedFolder(root: root)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: staged.path)) ?? []
        var found: [(Entry, URL)] = []
        for name in names where !name.hasPrefix(".") {
            let folder = staged.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("entry.json")),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.id == name else { continue }
            found.append((entry, folder))
        }
        return found.sorted { $0.0.created < $1.0.created }
    }

    /// (Build 5, Codex round 1, finding 2) The app claims an entry before it
    /// takes it: its folder renamed to `.taking-<id>`. Nil: it could not be
    /// (the entry is then not taken at all).
    static func claim(_ folder: URL, id: String) -> URL? {
        let claimed = folder.deletingLastPathComponent().appendingPathComponent(".taking-" + id, isDirectory: true)
        return (try? FileManager.default.moveItem(at: folder, to: claimed)) != nil ? claimed : nil
    }

    /// Removes an entry (taken, or for a chat that is gone).
    static func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
    }

    /// What is left that is not a live entry: committed folders without a
    /// readable manifest, and `.work-` folders older than `abandonedAfter`.
    static func sweep(root: URL, now: Date = Date(), taken: Set<String> = []) {
        let staged = stagedFolder(root: root)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: staged.path)) ?? []
        for name in names {
            let folder = staged.appendingPathComponent(name, isDirectory: true)
            if name.hasPrefix(".work-") {
                let made = (try? FileManager.default.attributesOfItem(atPath: folder.path)[.modificationDate] as? Date) ?? .distantPast
                if now.timeIntervalSince(made) > abandonedAfter { remove(folder) }
            } else if name.hasPrefix(".taking-") {
                // (Codex round 2) claimed by an app that was ended while taking
                // it in: offered again (its manifest is there; what of it was
                // already moved out is skipped), unless an entry of that id is
                // there already.
                let id = String(name.dropFirst(".taking-".count))
                let back = staged.appendingPathComponent(id, isDirectory: true)
                // (Codex round 3) taken already (its removal failed): not offered again.
                if taken.contains(id) || FileManager.default.fileExists(atPath: back.path) { remove(folder) }
                else { try? FileManager.default.moveItem(at: folder, to: back) }
            } else if !name.hasPrefix("."), !FileManager.default.fileExists(atPath: folder.appendingPathComponent("entry.json").path) {
                // (Codex round 3) only a manifest that is not there: one that is
                // there and cannot be read now is kept.
                remove(folder)
            }
        }
    }

    /// Every entry, written or being written (a pairing ended, the app's
    /// targets cannot be told).
    static func removeAll(root: URL) {
        try? FileManager.default.removeItem(at: stagedFolder(root: root))
    }

    /// A shared file's name as the composer shows it: its last path
    /// component, no control characters, not empty, at most 120 characters.
    static func cleanName(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent
        let clean = String(last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return "file" }
        return String(clean.prefix(120))
    }
}
