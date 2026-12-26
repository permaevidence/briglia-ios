import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// (Fifth slice) choosing the files a message carries: photos from the
// library or the camera, any file from Files, and voice notes. The bytes are
// read here once, then handed to the link (`AppStore.attach`); nothing is
// kept by the views.

enum FilePicking {
    /// (Media slice) a photo or a video of the library, prepared in the
    /// media queue (compressed by default; "Full quality" sends the
    /// original): what `MediaQueue.begin` runs.
    static func work(for item: PhotosPickerItem) -> (name: String, kind: PickedFile.Kind,
                                                       work: @Sendable (@escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal>) {
        let types = item.supportedContentTypes
        if let movie = types.first(where: { $0.conforms(to: .movie) || $0.conforms(to: .audiovisualContent) }) {
            let ext = movie.preferredFilenameExtension ?? "mov"
            return ("video.\(ext)", .video, { progress in
                // A file representation (not the whole video in memory),
                // copied into the scratch folder, compressed, then deleted.
                guard let picked = try? await item.loadTransferable(type: PickedMovie.self) else { return .failure(.unreadable) }
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: picked.url)
                    return .failure(.cancelled)
                }
                return await VideoCompression.prepare(movie: picked.url, name: "video.\(ext)", type: movie, progress: progress)
            })
        }
        let type = types.first(where: { $0.conforms(to: .image) }) ?? .jpeg
        let ext = type.preferredFilenameExtension ?? "jpg"
        return ("photo.\(ext)", .photo, { _ in
            guard let data = try? await item.loadTransferable(type: Data.self) else { return .failure(.unreadable) }
            if Task.isCancelled { return .failure(.cancelled) }
            return PhotoCompression.prepare(data, name: "photo.\(ext)", type: type)
        })
    }

    /// A photo just taken with the camera (the same rule as the library's).
    static func work(for image: UIImage) -> @Sendable (@escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal> {
        let box = ImageBox(image)
        return { _ in PhotoCompression.prepare(box.image) }
    }

    #if DEBUG
    /// Test only (the `-labPickMedia <path>[,<path>…]` launch argument, the
    /// laboratory): a prepared photo or video stands for the library's
    /// choice (the system's picker runs outside the app). A video is copied
    /// into the scratch folder first, as the library's file representation is.
    static func labWork(path: String) -> (name: String, kind: PickedFile.Kind,
                                          work: @Sendable (@escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal>) {
        let url = URL(fileURLWithPath: path)
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let name = url.lastPathComponent
        if type.conforms(to: .movie) || type.conforms(to: .audiovisualContent) {
            return (name, .video, { progress in
                guard let copy = try? MediaScratch.newFile(url.pathExtension),
                      (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return .failure(.unreadable) }
                return await VideoCompression.prepare(movie: copy, name: name, type: type, progress: progress)
            })
        }
        return (name, .photo, { _ in
            guard let data = FileManager.default.contents(atPath: path) else { return .failure(.unreadable) }
            return PhotoCompression.prepare(data, name: name, type: type)
        })
    }
    #endif

    /// A file chosen in Files. Nil with `tooLarge` true: over 50 MB (it is
    /// not read at all).
    static func file(_ url: URL) -> (file: PickedFile?, tooLarge: Bool) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        if let size = values?.fileSize, size > PickedFile.maximumBytes { return (nil, true) }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return (nil, false) }
        guard data.count <= PickedFile.maximumBytes else { return (nil, true) }
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
        let isImage = type.conforms(to: .image)
        return (PickedFile(data: data, name: url.lastPathComponent, mime: type.preferredMIMEType ?? "application/octet-stream",
                           kind: isImage ? .photo : .file, dimensions: isImage ? dimensions(of: data) : nil), false)
    }

    static func dimensions(of data: Data) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        return "\(Int(image.size.width * image.scale))x\(Int(image.size.height * image.scale))"
    }
}

extension VoiceIdleTimer {
    static let shared = VoiceIdleTimer(
        read: { UIApplication.shared.isIdleTimerDisabled },
        write: { UIApplication.shared.isIdleTimerDisabled = $0 })
}

/// Records one voice note at a time.
/// The microphone is recorded as plain 16 kHz mono
/// sound into the media scratch folder (swept at every launch), then encoded
/// as Ogg Opus at 16 kbit/s (`VoiceCoding`), the size of a WhatsApp or
/// Telegram voice note; the recording is deleted once encoded.
@MainActor
final class VoiceRecorder {
    private(set) var display: VoiceIdleTimer.Session?
    private var recorder: AVAudioRecorder?
    private var url: URL?
    private(set) var startedAt: Date?

    /// Begins recording. False: the microphone may not be used (or the
    /// recording could not start).
    func start(while ownsMicrophone: () -> Bool = { true }) async -> Bool {
        guard ownsMicrophone() else { return false }
        discard()
        #if DEBUG
        // Test only (the laboratory): a prepared file stands for the
        // microphone, which a laboratory never uses.
        if UserDefaults.standard.string(forKey: "labVoiceFile") != nil {
            startedAt = Date()
            display = VoiceIdleTimer.Session(timer: .shared) { true }
            return true
        }
        #endif
        guard await AVAudioApplication.requestRecordPermission(), ownsMicrophone() else { return false }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
        } catch {
            return false
        }
        guard let target = try? MediaScratch.newFile("caf") else { return false }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: VoicePolicy.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        guard let recorder = try? AVAudioRecorder(url: target, settings: settings), recorder.record() else {
            try? FileManager.default.removeItem(at: target)
            return false
        }
        self.recorder = recorder
        url = target
        startedAt = Date()
        display = VoiceIdleTimer.Session(timer: .shared) { [weak recorder] in recorder?.isRecording == true }
        recorder.delegate = display
        return true
    }

    /// Ends the recording and gives it as an Ogg Opus voice note (nil:
    /// nothing usable). The encoding runs off the main thread.
    func finish() async -> PickedFile? {
        endDisplay()
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "labVoiceFile"), startedAt != nil {
            discard()
            let source = URL(fileURLWithPath: path)
            // (Build 5) test only: the laboratory's encoding made slow (seconds),
            // so that "behind at once after Send" falls inside it.
            let delay = UserDefaults.standard.double(forKey: "labVoiceDelay")
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            return await Task.detached { VoiceCoding.note(encoding: source) }.value
        }
        #endif
        guard let recorder, let url else { discard(); return nil }
        recorder.stop()
        self.recorder = nil
        self.url = nil
        startedAt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let note = await Task.detached { VoiceCoding.note(encoding: url) }.value
        try? FileManager.default.removeItem(at: url)
        return note
    }

    func discard() {
        endDisplay()
        recorder?.stop()
        recorder = nil
        if let url { try? FileManager.default.removeItem(at: url) }
        url = nil
        startedAt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func endDisplay() {
        display?.end()
        display = nil
    }
}

/// (Media slice) a video of the library as a file: the picker hands a
/// temporary file, which is copied into the scratch folder before it goes.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in SentTransferredFile(movie.url) } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = try MediaScratch.newFile(ext)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// A camera photo handed to the preparing work (UIImage is read-only once made).
private final class ImageBox: @unchecked Sendable {
    let image: UIImage
    init(_ image: UIImage) { self.image = image }
}

/// The files chosen for the next message, above the composer. (Media
/// slice) also the photos and videos still being prepared (a video with its
/// progress; × cancels it), and the message's "Full quality" switch when a
/// photo or a video has an original.
struct AttachmentTray: View {
    let files: [ComposerFile]
    var preparing: [MediaQueue.Item] = []
    var fullQuality = false
    var onFullQuality: (Bool) -> Void = { _ in }
    var onRemove: (UUID) -> Void
    var onCancel: (UUID) -> Void = { _ in }

    private var offersFullQuality: Bool { files.contains(where: \.hasFullQuality) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(files) { file in
                        let shown = file.shown(fullQuality: fullQuality)
                        let name = file.kind == .voice ? L("Voice note") : shown.name
                        chip(symbol: Self.symbol(file.kind), poster: file.poster, name: name,
                             detail: fullQuality && file.fullTooLarge
                                ? L("Over 50 MB at full quality")
                                : ByteCountFormatter.string(fromByteCount: Int64(shown.size), countStyle: .file),
                             warn: fullQuality && file.fullTooLarge,
                             remove: Text("Remove \(name)")) { onRemove(file.id) }
                            .accessibilityIdentifier("composer.file")
                    }
                    ForEach(preparing) { item in
                        chip(symbol: Self.symbol(item.kind), poster: item.poster, name: item.name, detail: Self.progressWords(item), warn: false,
                             progress: item.progress, remove: Text("Cancel \(item.name)")) { onCancel(item.id) }
                            .accessibilityIdentifier("composer.preparing")
                    }
                }
            }
            if offersFullQuality {
                Toggle(isOn: Binding(get: { fullQuality }, set: { onFullQuality($0) })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Full quality").font(.footnote.weight(.medium)).foregroundStyle(Palette.ink)
                        Text(fullQuality ? L("Originals, larger, with their details such as location.") : L("Compressed, like most chat apps."))
                            .font(.caption2).foregroundStyle(Palette.inkSoft)
                    }
                }
                .toggleStyle(.switch)
                .tint(Palette.chestnut)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("composer.fullQuality")
            }
        }
    }

    static func symbol(_ kind: PickedFile.Kind) -> String {
        switch kind {
        case .photo: "photo"
        case .voice: "waveform"
        case .video: "video"
        case .file: "doc.text"
        }
    }

    static func progressWords(_ item: MediaQueue.Item) -> String {
        guard let progress = item.progress else { return L("Preparing…") }
        return String(format: L("Compressing… %d%%"), Int((progress * 100).rounded(.down)))
    }

    private func chip(symbol: String, poster: Data? = nil, name: String, detail: String, warn: Bool, progress: Double? = nil,
                      remove: Text, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            // (Build 3) a video's thumbnail, once made; else its symbol.
            if let poster, let image = UIImage(data: poster) {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(.white).shadow(radius: 1))
                    // (Its chip's identifier, composer.file or composer.preparing,
                    // is the one the system reports for it: found by the lab.)
                    .accessibilityLabel(Text("Video"))
            } else {
                Image(systemName: symbol).foregroundStyle(Palette.chestnut)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.caption.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                Text(detail).font(.caption2).foregroundStyle(warn ? Palette.warn : Palette.inkSoft).lineLimit(1)
                if let progress {
                    ProgressView(value: progress).progressViewStyle(.linear).tint(Palette.chestnut).frame(width: 90)
                }
            }
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.inkSoft)
            }
            .accessibilityLabel(remove)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 220)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
    }
}

/// The system camera, for one photo.
struct CameraPicker: UIViewControllerRepresentable {
    var onPhoto: (UIImage?) -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPhoto: onPhoto) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onPhoto: (UIImage?) -> Void
        init(onPhoto: @escaping (UIImage?) -> Void) { self.onPhoto = onPhoto }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onPhoto(info[.originalImage] as? UIImage)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onPhoto(nil) }
    }
}
