import Foundation
import UIKit
import UniformTypeIdentifiers

/// (Build 5) Copies what another app shares into a staged entry
/// (`SharedStaging.Draft`), one item at a time, without reading a photo or a
/// video into memory: the system hands a file (`loadFileRepresentation`),
/// valid only inside its callback, and it is copied there, by a streaming
/// copy. A share extension has about 120 MB of memory.
///
/// - a video: as a file; compressed later by the app, at Send's rule.
/// - a photo: as a file (or, from an app that offers only an image object,
///   that image as JPEG); compressed later by the app.
/// - a web link or a text: into the entry's text.
/// - anything else with a file: a plain file, refused here over 50 MB.
/// - at most 10 files: the rest is counted as not added.
struct ItemLoader {
    struct Outcome: Equatable {
        var files = 0
        var texts = 0
        /// Over the ten-file limit.
        var overLimit = 0
        /// A plain file over 50 MB, or one that could not be read.
        var refused = 0
        /// (Codex round 1) the text was longer than an entry keeps.
        var textShortened = false
    }

    let providers: [NSItemProvider]

    /// Copies every provider's item into `draft`.
    func load(into draft: inout SharedStaging.Draft) async -> Outcome {
        var outcome = Outcome()
        for provider in providers {
            switch Self.choose(provider) {
            case .movie(let type):
                guard draft.items.count < SharedStaging.maximumFiles else { outcome.overLimit += 1; continue }
                if await copyFile(provider, type: type, kind: .video, into: &draft) { outcome.files += 1 } else { outcome.refused += 1 }
            case .image(let type):
                guard draft.items.count < SharedStaging.maximumFiles else { outcome.overLimit += 1; continue }
                if await copyFile(provider, type: type, kind: .photo, into: &draft) {
                    outcome.files += 1
                } else if await imageObject(provider, into: &draft) {
                    outcome.files += 1
                } else {
                    outcome.refused += 1
                }
            case .fileURL:
                guard draft.items.count < SharedStaging.maximumFiles else { outcome.overLimit += 1; continue }
                if await copyFileURL(provider, into: &draft) { outcome.files += 1 } else { outcome.refused += 1 }
            case .webURL:
                if let url = await loadURL(provider) {
                    draft.texts.append(url.absoluteString)
                    outcome.texts += 1
                }
            case .text:
                if let text = await loadText(provider), !text.isEmpty {
                    draft.texts.append(text)
                    outcome.texts += 1
                }
            case .data(let type):
                guard draft.items.count < SharedStaging.maximumFiles else { outcome.overLimit += 1; continue }
                if await copyFile(provider, type: type, kind: .file, into: &draft) { outcome.files += 1 } else { outcome.refused += 1 }
            case nil:
                outcome.refused += 1
            }
        }
        return outcome
    }

    enum Choice: Equatable {
        case movie(UTType), image(UTType), fileURL, webURL, text, data(UTType)
    }

    /// What a provider is taken as, by the types it offers (in its order of
    /// preference for each kind).
    static func choose(_ provider: NSItemProvider) -> Choice? {
        choose(provider.registeredTypeIdentifiers.compactMap(UTType.init))
    }

    static func choose(_ types: [UTType]) -> Choice? {
        if let movie = types.first(where: { $0.conforms(to: .movie) }) { return .movie(movie) }
        if let image = types.first(where: { $0.conforms(to: .image) }) { return .image(image) }
        if types.contains(where: { $0.conforms(to: .fileURL) }) { return .fileURL }
        if types.contains(where: { $0 == .url || ($0.conforms(to: .url) && !$0.conforms(to: .fileURL)) }) { return .webURL }
        if let data = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .text) }) { return .data(data) }
        if types.contains(where: { $0.conforms(to: .text) }) { return .text }
        return nil
    }

    // MARK: Loading

    private func copyFile(_ provider: NSItemProvider, type: UTType, kind: SharedStaging.Kind, into draft: inout SharedStaging.Draft) async -> Bool {
        let folder = draft.folder
        let index = draft.items.count
        let file = "item-\(index)"
        let copied: (name: String, size: Int)? = await withCheckedContinuation { done in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                // Valid only here: copied now, by a streaming copy.
                guard let url else { return done.resume(returning: nil) }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                if kind == .file, size > SharedStaging.maximumFileBytes { return done.resume(returning: nil) }
                guard (try? FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(file))) != nil else {
                    return done.resume(returning: nil)
                }
                done.resume(returning: (url.lastPathComponent, size))
            }
        }
        guard let copied else { return false }
        draft.record(file: file, name: Self.name(provider.suggestedName, fallback: copied.name, type: type), kind: kind, type: type.identifier)
        return true
    }

    /// A file shared as a link to it (Files, some apps): copied while its
    /// access lasts.
    private func copyFileURL(_ provider: NSItemProvider, into draft: inout SharedStaging.Draft) async -> Bool {
        guard let url = await loadURL(provider), url.isFileURL else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
        let kind = Self.kind(of: type)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if kind == .file, size > SharedStaging.maximumFileBytes { return false }
        do {
            try draft.add(copyOf: url, name: url.lastPathComponent, kind: kind, type: type?.identifier)
            return true
        } catch {
            return false
        }
    }

    /// An image offered only as an object (a screenshot editor, some apps).
    private func imageObject(_ provider: NSItemProvider, into draft: inout SharedStaging.Draft) async -> Bool {
        guard provider.canLoadObject(ofClass: UIImage.self) else { return false }
        let data: Data? = await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                done.resume(returning: (object as? UIImage)?.jpegData(compressionQuality: 0.9))
            }
        }
        guard let data else { return false }
        return (try? draft.add(data: data, name: Self.name(provider.suggestedName, fallback: "photo", type: .jpeg), kind: .photo,
                               type: UTType.jpeg.identifier)) != nil
    }

    private func loadURL(_ provider: NSItemProvider) async -> URL? {
        guard provider.canLoadObject(ofClass: URL.self) else { return nil }
        return await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
        }
    }

    private func loadText(_ provider: NSItemProvider) async -> String? {
        guard provider.canLoadObject(ofClass: String.self) else { return nil }
        return await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: String.self) { text, _ in done.resume(returning: text) }
        }
    }

    // MARK: Names and kinds

    static func kind(of type: UTType?) -> SharedStaging.Kind {
        guard let type else { return .file }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .image) { return .photo }
        return .file
    }

    /// The name shown: the provider's suggestion with the type's extension,
    /// or the file's own name.
    static func name(_ suggested: String?, fallback: String, type: UTType) -> String {
        guard let suggested, !suggested.isEmpty else { return SharedStaging.cleanName(fallback) }
        let ext = type.preferredFilenameExtension ?? ""
        let has = !(suggested as NSString).pathExtension.isEmpty
        return SharedStaging.cleanName(has || ext.isEmpty ? suggested : suggested + "." + ext)
    }
}
