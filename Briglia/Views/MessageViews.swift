import QuickLook
import SwiftUI

/// One message. The user's own messages sit in a cream bubble on the right;
/// the assistant's replies are plain full-width prose, which keeps long
/// answers dense and readable.
struct MessageRow: View {
    @Environment(AppStore.self) private var store
    let message: ChatMessage

    var body: some View {
        switch message.sender {
        case .user: userRow
        case .assistant: assistantRow
        }
    }

    private var userRow: some View {
        VStack(alignment: .trailing, spacing: 5) {
            ForEach(message.attachments) { AttachmentView(attachment: $0) }
            if let voice = message.voice { VoiceNoteView(note: voice) }
            if !message.text.isEmpty {
                Text(message.text)
                    .font(.body)
                    .lineSpacing(3)
                    .foregroundStyle(Palette.ink)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Palette.cream, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            deliveryLine
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
        .contextMenu { copyButton }
    }

    @ViewBuilder private var copyButton: some View {
        let text = message.text.isEmpty ? (message.voice?.transcript ?? "") : message.text
        if !text.isEmpty {
            Button { UIPasteboard.general.string = text } label: { Label("Copy", systemImage: "doc.on.doc") }
        }
    }

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let label = originLabel {
                Label(label.title, systemImage: label.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.chestnut)
            }
            if !message.text.isEmpty { Prose(text: message.text) }
            ForEach(message.attachments) { AttachmentView(attachment: $0) }
            if !message.choices.isEmpty { choices }
            Text(message.date.clock)
                .font(.caption2)
                .foregroundStyle(Palette.inkFaint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu { copyButton }
    }

    private var choices: some View {
        HStack(spacing: 8) {
            if let chosen = message.chosen {
                Label(chosen, systemImage: "checkmark")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.inkSoft)
            } else {
                ForEach(message.choices) { choice in
                    Button { store.choose(choice, in: message) } label: {
                        Text(choice.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(choice.isPrimary ? Palette.onChestnut : Palette.chestnut)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 38)
                            .background {
                                if choice.isPrimary { Capsule().fill(Palette.chestnut) }
                                else { Capsule().strokeBorder(Palette.chestnut.opacity(0.45), lineWidth: 1) }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 2)
    }

    private var deliveryLine: some View {
        HStack(spacing: 4) {
            switch message.delivery {
            case .sending:
                Text("Sending…")
            case .sent:
                // A relay holds it: it left the phone. No mark of its own.
                Text(message.date.clock)
            case .seen:
                // The computer has it: one plain tick. It is the
                // protocol's receipt, not anyone having read it.
                Text(message.date.clock)
                Image(systemName: "checkmark")
                    .accessibilityLabel(Text("Received by your computer"))
            case .waiting:
                Image(systemName: "clock")
                Text("Waiting for your computer")
            case .failed where !message.canRetry:
                // A text of an earlier connection: it can be sent again
                // once the phone is connected to that assistant again.
                Label("Not sent", systemImage: "exclamationmark.circle")
                    .foregroundStyle(Palette.stop)
            case .failed:
                Button { store.retry(message) } label: {
                    Label("Not sent. Tap to try again", systemImage: "exclamationmark.circle")
                        .foregroundStyle(Palette.stop)
                }
                .buttonStyle(.plain)
            case .refused:
                Label("Not accepted by your computer", systemImage: "exclamationmark.circle")
                    .foregroundStyle(Palette.stop)
            case .notSentTooLarge:
                // (Round 1, R10) the computer never saw it.
                Label("Not sent: too large without a file host", systemImage: "exclamationmark.circle")
                    .foregroundStyle(Palette.stop)
            case .notUploaded:
                Label("Not sent: the upload didn't finish", systemImage: "exclamationmark.circle")
                    .foregroundStyle(Palette.stop)
            case .unknown where !message.canRetry:
                Label("May not have been delivered", systemImage: "questionmark.circle")
                    .foregroundStyle(Palette.warn)
            case .unknown:
                Button { store.retry(message) } label: {
                    Label("May not have been delivered. Tap to send again", systemImage: "questionmark.circle")
                        .foregroundStyle(Palette.warn)
                }
                .buttonStyle(.plain)
            case .resent:
                // A text of an earlier connection that was sent again
                // later: it is in the chat again, further down.
                Text(message.date.clock)
                Text("Sent again later")
            }
        }
        .font(.caption2)
        .foregroundStyle(message.delivery == .waiting ? Palette.warn : Palette.inkFaint)
    }

    private var originLabel: (title: LocalizedStringKey, symbol: String)? {
        switch message.origin {
        case .reply: nil
        case .reminder: ("Reminder", "bell")
        case .watcher: ("Watcher", "binoculars")
        case .background: ("Finished in the background", "checkmark.circle")
        case .update: ("Update", "arrow.down.circle")
        case .notice: ("Notice", "info.circle")
        }
    }
}

struct AttachmentView: View {
    let attachment: Attachment
    @State private var viewing = false

    var body: some View {
        switch attachment.kind {
        case .photo(let picture):
            Button { viewing = true } label: {
                SamplePictureView(picture: picture)
                    .frame(width: 230, height: picture == .chart ? 150 : 170)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Photo"))
            .fullScreenCover(isPresented: $viewing) { PhotoViewer(picture: picture) }
        case .document(let name, let detail):
            HStack(spacing: 12) {
                Image(systemName: "doc.text")
                    .font(.title3)
                    .foregroundStyle(Palette.chestnut)
                    .frame(width: 40, height: 40)
                    .background(Palette.cream, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(Palette.inkSoft)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.down.to.line").font(.subheadline).foregroundStyle(Palette.inkSoft)
            }
            .padding(10)
            .frame(maxWidth: 300)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
        case .file(let file):
            FileAttachmentView(file: file)
        }
    }
}

/// (Fifth slice) a real file: a photo shown as one once it is kept; any other
/// file (a voice note too) as a row; while it is fetched, and if it never came,
/// the row says so. (Media slice) a tap opens a named copy (`NamedCopies`):
/// a photo or a video in the full-screen viewer (`MediaViewer`), any other
/// file in Quick Look under its own name and type; the copy goes when it closes.
struct FileAttachmentView: View {
    let file: FileShown
    @State private var preview: URL?
    @State private var viewing: Viewing?
    @State private var cannotOpen = false
    /// (Build 3) a kept video's poster: made, being made, or unavailable (the plain row).
    @State private var poster: PosterLoad = .loading

    enum PosterLoad {
        case loading
        case shown(UIImage, Double?)
        case unavailable
    }

    /// "Video, 0:12" (the duration when known).
    static func videoLabel(_ seconds: Double?) -> Text {
        guard let seconds else { return Text("Video") }
        return Text("Video, \(VideoPosterPolicy.durationText(seconds))")
    }

    struct Viewing: Identifiable {
        let id = UUID()
        let copy: URL
        let kind: MediaViewer.Kind
    }

    var body: some View {
        content
            // (Found by the laboratory) two presentations on one view: SwiftUI
            // honours only the outer one, and Quick Look's hid the viewer. The
            // viewer is presented from a view of its own.
            .background { Color.clear.fullScreenCover(item: $viewing) { item in MediaViewer(file: item.copy, kind: item.kind) } }
            .quickLookPreview($preview)
            .onChange(of: preview) { old, new in
                // Quick Look closed (or showed another): its copy goes.
                if let old, old != new { NamedCopies.discard(old) }
            }
            .onDisappear {
                // The row went (its chat erased, another chat on the screen).
                if let preview { NamedCopies.discard(preview) }
            }
            .alert(Text("This file cannot be opened."), isPresented: $cannotOpen) {
                Button("OK", role: .cancel) { }
            }
    }

    /// Opens the kept file `url` the way its kind is shown.
    private func open(_ url: URL) {
        guard let copy = try? NamedCopies.make(from: url, name: file.name, mime: file.mime) else {
            cannotOpen = true
            return
        }
        if file.isPhoto {
            viewing = Viewing(copy: copy, kind: .photo)
        } else if file.isVideo {
            viewing = Viewing(copy: copy, kind: .video)
        } else {
            preview = copy
        }
    }

    @ViewBuilder private var content: some View {
        switch file.state {
        case .kept(let url) where file.isPhoto:
            if let image = UIImage(contentsOfFile: url.path) {
                Button { open(url) } label: {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: 230, height: 170)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Photo"))
                .accessibilityIdentifier("file.photo")
            } else {
                row(detail: L("This photo cannot be shown."))
            }
        case .kept(let url) where file.isVoice:
            // (Media slice) a voice note plays in its bubble, both ways.
            VoiceBubble(url: url)
        case .kept(let url) where file.isVideo:
            // (Build 3) a video as chat apps show one: its frame, a play
            // button and its duration; made lazily, off the interface's
            // thread. While it is made: a plain tile; when it cannot be: the
            // plain row. A tap opens the player either way.
            Group {
                switch poster {
                case .shown(let image, let seconds):
                    Button { open(url) } label: { VideoPosterTile(image: image, seconds: seconds) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Self.videoLabel(seconds))
                        .accessibilityHint(Text("Opens the video."))
                case .loading:
                    Button { open(url) } label: { VideoPosterTile(image: nil, seconds: nil) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Video"))
                        .accessibilityHint(Text("Opens the video."))
                case .unavailable:
                    Button { open(url) } label: { row(detail: detail) }
                        .buttonStyle(.plain)
                }
            }
            .accessibilityIdentifier("file.video")
            .task(id: url.path) {
                #if DEBUG
                if url == MockLink.portraitURL {
                    // Let the automatic prepend finish with the loading tile.
                    guard case .loading = poster else { return }
                    try? await Task.sleep(for: .seconds(1.25))
                    guard !Task.isCancelled else { return }
                    let size = CGSize(width: 90, height: 160)
                    let image = UIGraphicsImageRenderer(size: size).image { context in
                        UIColor.systemIndigo.setFill()
                        context.fill(CGRect(origin: .zero, size: size))
                    }
                    poster = .shown(image, 7)
                    return
                }
                #endif
                let made = await VideoPosters.shared.poster(for: url, mime: file.mime)
                let image = made.flatMap { UIImage(data: $0.jpeg) }
                poster = image.map { .shown($0, made?.seconds) } ?? .unavailable
            }
        case .kept(let url):
            Button { open(url) } label: { row(detail: detail) }
                .buttonStyle(.plain)
                .accessibilityIdentifier(file.isVoice ? "file.voice" : file.isVideo ? "file.video" : "file.document")
        case .receiving:
            row(detail: L("Receiving…")).accessibilityIdentifier("file.receiving")
        case .unreceived:
            row(detail: L("This file could not be received.")).accessibilityIdentifier("file.unreceived")
        case .notOnPhone:
            row(detail: detail).accessibilityIdentifier("file.sent")
        case .notReceived:
            row(detail: L("This file was not received.")).accessibilityIdentifier("file.notReceived")
        case .notSavedYet:
            row(detail: L("Not saved on this phone yet. Trying again.")).accessibilityIdentifier("file.notSavedYet")
        }
    }

    private var detail: String {
        var parts: [String] = []
        if file.isVoice { parts.append(L("Voice note")) }
        if file.isVideo { parts.append(L("Video")) }
        if let size = file.size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }

    private func row(detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: file.isVoice ? "waveform" : file.isPhoto ? "photo" : file.isVideo ? "video" : "doc.text")
                .font(.title3)
                .foregroundStyle(Palette.chestnut)
                .frame(width: 40, height: 40)
                .background(Palette.cream, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(Palette.inkSoft) }
            }
            Spacer(minLength: 8)
        }
        .padding(10)
        .frame(maxWidth: 300)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
    }
}

/// Reserve the same space while loading and when the poster arrives.
struct VideoPosterTile: View {
    let image: UIImage?
    let seconds: Double?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .accessibilityIdentifier("video.poster")
            } else {
                Palette.cream
                    .overlay(alignment: .topLeading) {
                        Image(systemName: "video").font(.subheadline).foregroundStyle(Palette.inkSoft).padding(10)
                    }
                    .accessibilityIdentifier("video.placeholder")
            }
            Image(systemName: "play.fill")
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(Color.black.opacity(0.45), in: Circle())
                .accessibilityHidden(true)
        }
        .frame(width: 230, height: 170)
        .overlay(alignment: .bottomLeading) {
            if let seconds {
                Text(VideoPosterPolicy.durationText(seconds))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(8)
                    .accessibilityIdentifier("video.duration")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct VoiceNoteView: View {
    let note: VoiceNote
    private let bars: [CGFloat] = [6, 10, 16, 9, 20, 14, 8, 18, 22, 12, 7, 15, 19, 10, 6, 13, 17, 9, 5, 11, 8, 4]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "play.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.onChestnut)
                    .frame(width: 30, height: 30)
                    .background(Palette.chestnut, in: Circle())
                HStack(alignment: .center, spacing: 2.5) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, height in
                        Capsule().fill(Palette.chestnut.opacity(0.55)).frame(width: 2.5, height: height)
                    }
                }
                .frame(height: 24)
                Text(String(format: "0:%02d", note.seconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.inkSoft)
            }
            if let transcript = note.transcript {
                Text(transcript)
                    .font(.subheadline)
                    .lineSpacing(2)
                    .foregroundStyle(Palette.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: 290, alignment: .leading)
        .background(Palette.cream, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityLabel(Text("Voice note"))
    }
}

/// Full-screen picture viewer with save and share.
struct PhotoViewer: View {
    @Environment(\.dismiss) private var dismiss
    let picture: SamplePicture

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            SamplePictureView(picture: picture)
                .aspectRatio(picture == .chart ? 230.0 / 150 : 230.0 / 170, contentMode: .fit)
                .frame(maxHeight: .infinity)
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 40, height: 40).background(.white.opacity(0.16), in: Circle())
                }
                .accessibilityLabel(Text("Close"))
                Spacer()
                Button { } label: {
                    Image(systemName: "square.and.arrow.up").font(.body.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 40, height: 40).background(.white.opacity(0.16), in: Circle())
                }
                .accessibilityLabel(Text("Share or save"))
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }
}

/// Stand-ins for real pictures, drawn in code so the demo ships no photos.
struct SamplePictureView: View {
    let picture: SamplePicture

    var body: some View {
        Canvas { context, size in
            switch picture {
            case .letter: drawLetter(&context, size)
            case .chart: drawChart(&context, size)
            }
        }
    }

    private func drawLetter(_ context: inout GraphicsContext, _ size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .linearGradient(Gradient(colors: [Color(red: 0.47, green: 0.33, blue: 0.24), Color(red: 0.33, green: 0.22, blue: 0.16)]),
                                           startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)))
        context.translateBy(x: size.width / 2, y: size.height / 2)
        context.rotate(by: .degrees(-5))
        let sheet = CGRect(x: -size.width * 0.34, y: -size.height * 0.46, width: size.width * 0.68, height: size.height * 1.05)
        context.fill(Path(sheet.offsetBy(dx: 3, dy: 5)), with: .color(.black.opacity(0.25)))
        context.fill(Path(sheet), with: .color(Color(red: 0.97, green: 0.96, blue: 0.93)))
        context.fill(Path(CGRect(x: sheet.minX + 14, y: sheet.minY + 14, width: 34, height: 10)),
                     with: .color(Color(red: 0.2, green: 0.45, blue: 0.7)))
        var y = sheet.minY + 40
        let widths: [CGFloat] = [0.55, 0.8, 0.78, 0.82, 0.6, 0, 0.8, 0.76, 0.81, 0.42, 0, 0.8, 0.7]
        for width in widths {
            if width > 0 {
                context.fill(Path(CGRect(x: sheet.minX + 14, y: y, width: (sheet.width - 28) * width, height: 3)),
                             with: .color(.black.opacity(0.5)))
            }
            y += 9
        }
    }

    private func drawChart(_ context: inout GraphicsContext, _ size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Palette.surface))
        let base = size.height - 34
        let values: [(String, CGFloat, Bool)] = [("SunTech", 0.62, false), ("Fronius", 0.9, true), ("Huawei", 0.74, false)]
        let width: CGFloat = 38
        let gap = (size.width - 40 - width * 3) / 2
        for line in 0..<4 {
            let y = base - CGFloat(line) * 28
            context.fill(Path(CGRect(x: 20, y: y, width: size.width - 40, height: 0.5)), with: .color(Palette.line))
        }
        for (index, value) in values.enumerated() {
            let x = 20 + CGFloat(index) * (width + gap)
            let height = (base - 18) * value.1
            let bar = Path(roundedRect: CGRect(x: x, y: base - height, width: width, height: height), cornerRadius: 5)
            context.fill(bar, with: .color(value.2 ? Palette.chestnut : Palette.chestnut.opacity(0.32)))
            context.draw(Text(value.0).font(.caption2).foregroundStyle(Palette.inkSoft),
                         at: CGPoint(x: x + width / 2, y: base + 14))
        }
    }
}

/// (Media slice) a voice note kept on
/// this phone, sent or received: Play/Pause, a bar that can be dragged, and
/// the elapsed and total time. One note plays at a time (`VoicePlayer`).
struct VoiceBubble: View {
    let url: URL
    @Environment(AppStore.self) private var store
    @State private var length: TimeInterval?
    /// The bar while a finger drags it (the player follows on release).
    @State private var dragging: Double?

    /// The kept voice notes among `messages` (their files' paths).
    static func keys(in messages: [ChatMessage]) -> Set<String> {
        var keys = Set<String>()
        for message in messages {
            for attachment in message.attachments {
                if case .file(let file) = attachment.kind, file.isVoice, case .kept(let url) = file.state { keys.insert(url.path) }
            }
        }
        return keys
    }

    var body: some View {
        let player = store.voice
        let current = player.isCurrent(url)
        let playing = current && player.phase == .playing
        let total = current && player.duration > 0 ? player.duration : (length ?? 0)
        let elapsed = dragging ?? (current ? player.position : 0)
        HStack(spacing: 10) {
            Button { player.toggle(url) } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.onChestnut)
                    .frame(width: 34, height: 34)
                    .background(Palette.chestnut, in: Circle())
            }
            .buttonStyle(.plain)
            // (Found by the Italian laboratory scene) a ternary of literals is a
            // String, which Text shows as it is: each label is its own key.
            .accessibilityLabel(playing ? Text("Pause voice note") : Text("Play voice note"))
            .accessibilityIdentifier("voice.play")
            VStack(alignment: .leading, spacing: 2) {
                Slider(value: Binding(get: { min(elapsed, max(total, 0.01)) }, set: { dragging = $0 }),
                       in: 0...max(total, 0.01)) { editing in
                    if !editing, let dragging {
                        player.seek(url, to: dragging)
                        self.dragging = nil
                    }
                }
                .tint(Palette.chestnut)
                .accessibilityLabel(Text("Voice note"))
                .accessibilityIdentifier("voice.progress")
                Text("\(Self.clock(elapsed)) / \(Self.clock(total))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.inkSoft)
                    .accessibilityIdentifier("voice.time")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 260)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice.bubble")
        .task(id: url) { length = await VoiceCoding.length(of: url) }
        .alert(Text("This voice note cannot be played."), isPresented: Binding(
            get: { player.failed == url.path }, set: { if !$0 { player.failed = nil } })) {
            Button("OK", role: .cancel) { }
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}
