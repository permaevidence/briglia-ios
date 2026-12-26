import Darwin
import Foundation
import UniformTypeIdentifiers

/// The provider's URL is read-only, even for an apparent Inbox delivery.
/// There is no atomic "unlink only this inode" for an incoming pathname.
/// Only a newly created private file ever reaches a consuming media API.
final class OpenFile: Sendable {
    let name: String
    let kind: SharedStaging.Kind
    private let type: UTType?
    private let copy: URL
    private let identity: Identity

    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private init(copy: URL, identity: Identity, name: String, kind: SharedStaging.Kind, type: UTType?) {
        self.copy = copy
        self.identity = identity
        self.name = name
        self.kind = kind
        self.type = type
    }

    deinit {
        // VideoCompression may already have consumed this private copy.
        if Self.regular(copy).map(Identity.init) == identity { unlink(copy.path) }
    }

    private static func regular(_ url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        return info
    }

    typealias Write = (FileHandle, Data) throws -> Void

    /// Synchronous file coordination belongs on the worker, including
    /// provider metadata, security scope and any download it triggers.
    static func read(_ url: URL, scratch: URL,
                     write: @escaping Write = { try $0.write(contentsOf: $1) }) -> OpenFile? {
        guard url.isFileURL, !url.path.utf8.contains(0), !Task.isCancelled else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        // Do not follow a link even if coordination resolves it to a file.
        var before = stat()
        let exists = lstat(url.path, &before) == 0
        guard !exists || before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        let expected = exists ? Identity(before) : nil
        var error: NSError?
        var staged: OpenFile?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { provided in
            guard provided.isFileURL, !Task.isCancelled else { return }
            staged = try? stage(provided, original: url, expected: expected,
                                scratch: scratch, write: write)
        }
        guard error == nil, !Task.isCancelled else { return nil }
        return staged
    }

    private static func stage(_ url: URL, original: URL, expected: Identity?, scratch: URL, write: Write) throws -> OpenFile? {
        guard let source = regular(url), expected == nil || expected == Identity(source),
              source.st_size > 0 else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              Identity(opened) == Identity(source), opened.st_size == source.st_size else { return nil }

        // A generic provider type must not downgrade a named photo/movie
        // to an unprocessed document.
        let types = [(try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType,
                     UTType(filenameExtension: original.pathExtension),
                     UTType(filenameExtension: url.pathExtension)].compactMap { $0 }
        let type = types.first { ShareIntake.kind(of: $0) != .file } ?? types.first
        let kind = ShareIntake.kind(of: type)
        guard kind != .file || opened.st_size <= PickedFile.maximumBytes else { return nil }
        let ext = kind == .video ? (type == .mpeg4Movie ? "mp4" : "mov") : "bin"
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var folder = stat()
        guard lstat(scratch.path, &folder) == 0, folder.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
        let destination = scratch.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        let out = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return nil }
        let output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        var created = stat()
        guard fstat(out, &created) == 0 else {
            try? output.close()
            // No proven identity. Leave this path to the launch sweep.
            return nil
        }
        let file = OpenFile(copy: destination, identity: Identity(created),
                            name: SharedStaging.cleanName(original.lastPathComponent), kind: kind, type: type)
        var remaining = opened.st_size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: min(256 * 1024, Int(remaining))), !chunk.isEmpty else { return nil }
            try write(output, chunk)
            remaining -= off_t(chunk.count)
        }
        try output.close()
        var after = stat()
        guard !Task.isCancelled, fstat(fd, &after) == 0, after.st_size == opened.st_size,
              after.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec,
              regular(url).map(Identity.init) == Identity(source),
              let saved = regular(destination), Identity(saved) == file.identity,
              saved.st_size == opened.st_size else { return nil }
        return file
    }

    func document() -> PickedFile? {
        guard kind == .file, Self.regular(copy).map(Identity.init) == identity,
              let data = try? Data(contentsOf: copy, options: .mappedIfSafe),
              !data.isEmpty, data.count <= PickedFile.maximumBytes else { return nil }
        let mime = type?.preferredMIMEType ?? UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return PickedFile(data: data, name: name, mime: mime, kind: .file)
    }

    func compress(_ progress: @escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard Self.regular(copy).map(Identity.init) == identity else { return .failure(.unreadable) }
        if kind == .video {
            return await VideoCompression.prepare(movie: copy, name: name, type: type, progress: progress)
        }
        guard kind == .photo, let data = try? Data(contentsOf: copy, options: .mappedIfSafe) else {
            return .failure(.unreadable)
        }
        return PhotoCompression.prepare(data, name: name, type: type)
    }
}
