import PhotosUI
import SwiftUI

enum ChatSheet: Identifiable {
    /// `settings` carries the name of the page to open, if any.
    case status, settings(String?), assistants, scanner
    var id: String {
        switch self {
        case .status: "status"
        case .settings: "settings"
        case .assistants: "assistants"
        case .scanner: "scanner"
        }
    }
}

struct ChatScreen: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: ChatSheet?
    /// The assistant Settings or Status were opened for. When it goes
    /// (the computer erased it) the sheet closes with it: what it showed,
    /// and every page and question opened in it, were about that one.
    @State private var sheetFor: String?
    /// (Fifth slice) the pickers of the + menu, and the voice recorder.
    @State private var choosingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var choosingFile = false
    @State private var takingPhoto = false
    @State private var recorder = VoiceRecorder()
    /// (Media slice) a recording being encoded (Send pressed): a second
    /// press sends nothing more.
    @State private var encodingVoice = false
    /// (Codex round 1, R2) where the open picker's or camera's result goes,
    /// and which recording is under way: taken when they begin.
    @State private var pickOrigin: String?
    @State private var voiceOrigin: AppStore.VoiceOrigin?
    let route: DebugRoute
    /// The phone was connected to an assistant from this screen (a new
    /// code scanned from a chat that was no longer connected).
    var onPaired: () -> Void = { }

    /// What is being typed or recorded is not this view's state: the
    /// store (the link behind it) keeps it with the chat it belongs to, so
    /// that it goes when that chat is erased (a wipe on the computer does
    /// not replace this view).
    private var draft: Binding<String> {
        Binding(get: { store.composerText }, set: { store.composerText = $0 })
    }

    /// Only the chat that owns the microphone can keep the display awake.
    /// Its recording bar can outlive capture while the note is encoded.
    private var activeVoiceID: UUID? {
        guard let voiceOrigin, scenePhase == .active, sheet == nil,
              !choosingPhotos, !choosingFile, !takingPhoto,
              store.current?.state.isDisconnected == false,
              store.stillRecording(voiceOrigin), store.isRecording else { return nil }
        return voiceOrigin.id
    }

    var body: some View {
        let assistant = store.current
        let messages = store.messages
        ZStack {
            Palette.paper.ignoresSafeArea()
            if messages.isEmpty, assistant?.state.isDisconnected == true {
                // A chat the phone keeps of an assistant it is no longer
                // connected to, with nothing in it: nothing to suggest.
                Color.clear
            } else if messages.isEmpty {
                EmptyChat(name: assistant?.name ?? "") { store.composerText = $0 }
            } else {
                messageList(messages)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                ChatHeader(assistant: assistant, canSwitch: true,
                           onTitle: { sheet = .assistants }, onSettings: { sheet = .settings(nil) })
                UpdatePanel(openStatus: { sheet = .status },
                            inFront: sheet == nil && !choosingPhotos && !choosingFile && !takingPhoto)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let assistant, assistant.state.isOffline { OfflineBanner() }
                if let assistant, case .working(let step, let since) = assistant.state {
                    // On the real link layer `since` is when the computer's
                    // document said "working", not the task's start: no
                    // elapsed time is shown as if it were.
                    ActivityBar(name: assistant.name, step: step, since: since, jobs: store.status.jobs.count,
                                showsElapsed: !store.isRemote, onTap: { sheet = .status })
                }
                if let assistant, assistant.state.isDisconnected {
                    // The chat can be read; nothing can be written into it.
                    DisconnectedBar(name: assistant.name, onScan: { sheet = .scanner })
                } else if store.isRecording {
                    RecordingBar(offset: store.isLive ? 0 : 7, onCancel: {
                        recorder.discard()
                        store.cancelRecording()
                        voiceOrigin = nil
                        store.isRecording = false
                    }, onSend: {
                        guard store.isLive else { store.sendRecording(nil); return }
                        guard !encodingVoice, let origin = voiceOrigin else { return }
                        encodingVoice = true
                        store.sendsPreparing += 1
                        Task { @MainActor in
                            let note = await recorder.finish()
                            encodingVoice = false
                            // Handed over below (or held for the user's answer).
                            defer { store.sendsPreparing -= 1 }
                            // (Build 5) with files in the composer the voice note
                            // goes with them; one too large at full quality is
                            // asked about first, as Send asks.
                            if note != nil, store.stillRecording(origin), store.composer.fullQualityTooLarge {
                                heldVoice = HeldVoice(note: note, origin: origin)
                                return
                            }
                            // Sent only if this recording is still the one under
                            // way, in the chat it began in.
                            store.finishRecording(note, origin: origin)
                        }
                    })
                } else {
                    let composer = store.composer
                    let preparing = store.media.items(in: store.composerPlace)
                    if !composer.files.isEmpty || !preparing.isEmpty {
                        AttachmentTray(files: composer.files, preparing: preparing, fullQuality: composer.fullQuality,
                                       onFullQuality: { store.composerFullQuality = $0 },
                                       onRemove: { store.detach($0) }, onCancel: { store.media.cancel($0) })
                    }
                    Composer(text: draft, name: assistant?.name ?? "", hasFiles: !composer.files.isEmpty,
                             isPreparing: !preparing.isEmpty,
                             canTakePhoto: CameraPicker.isAvailable,
                             onSend: {
                                 // (Media slice) an original over 50 MB with "Full
                                 // quality" on: asked first.
                                 if store.composer.fullQualityTooLarge { askingCompressed = true } else { store.sendComposed() }
                             },
                             onRecord: { startRecording() },
                             onLibrary: { chooseMedia() },
                             onCamera: {
                                 pickOrigin = store.beginPicking()
                                 takingPhoto = true
                             },
                             onFile: { chooseFile() })
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(Palette.paper)
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .status: StatusSheet(openSettings: { sheet = .settings($0.rawValue) }, askToStop: route.screen == "stopconfirm")
            case .settings(let page): SettingsScreen(initialName: page, onAddAssistant: { sheet = .scanner })
            case .assistants: AssistantsSheet(onAdd: { sheet = .scanner })
            case .scanner: ScannerScreen(onDone: { paired in
                sheet = nil
                if paired { onPaired() }
            })
            }
        }
        .onChange(of: sheet?.id) { _, opened in
            sheetFor = opened == nil ? nil : store.currentID
        }
        .onChange(of: store.assistants.map(\.id)) { _, ids in
            guard let sheetFor, !ids.contains(sheetFor) else { return }
            switch sheet {
            case .settings?, .status?: sheet = nil
            default: break
            }
        }
        // (Round 3, R3-2) Status is about a connected assistant: it closes
        // when the pairing ends and the chat stays (a plain unpair). Settings
        // shows the kept chat's own page then (`KeptChatSettings`).
        .onChange(of: store.current?.state.isDisconnected == true) { _, disconnected in
            guard disconnected, sheetFor == store.currentID, case .status? = sheet else { return }
            sheet = nil
        }
        // (Media slice) photos and videos, prepared in the media queue.
        .photosPicker(isPresented: $choosingPhotos, selection: $photoItems, maxSelectionCount: PickedFile.maximumCount,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            // For the chat the picker was opened in, or for none.
            guard let origin = pickOrigin else { return }
            pickOrigin = nil
            for item in items {
                let job = FilePicking.work(for: item)
                store.prepare(name: job.name, kind: job.kind, origin: origin, work: job.work)
            }
        }
        // (Media slice) the work of a chat that is no longer on the screen stops.
        .onChange(of: store.composerPlace) { _, place in
            store.media.keep(only: place)
            store.voice.stop()
        }
        // (Media slice) a voice note plays only while its chat is on the
        // screen and its message is in it.
        .onChange(of: VoiceBubble.keys(in: messages)) { _, keys in store.voice.keep(only: keys) }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if store.isLive { store.voice.setDisplayActive(phase == .active, timer: .shared) }
        }
        .onChange(of: activeVoiceID, initial: true) { _, id in
            recorder.display?.setActive(id != nil)
        }
        .onDisappear {
            recorder.display?.setActive(false)
            store.voice.stop()
        }
        .alert(Text(refusalWords), isPresented: refusalShown) {
            Button("OK", role: .cancel) { }
        }
        // (Build 5) a voice note recorded with a file too large at full quality.
        .alert(Text("Too large at full quality"), isPresented: heldVoiceShown, presenting: heldVoice) { held in
            Button("Send compressed") { store.finishRecording(held.note, origin: held.origin, compressTooLarge: true) }
            Button("Send the voice note alone") { store.finishRecording(held.note, origin: held.origin, voiceOnly: true) }
        } message: { _ in
            Text("At full quality, a file is larger than 50 MB and cannot be sent. Send it compressed with your voice note, or send the voice note alone?")
        }
        .alert(Text("Too large at full quality"), isPresented: $askingCompressed) {
            Button("Send compressed") { store.sendComposed(compressTooLarge: true) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("At full quality, a file is larger than 50 MB and cannot be sent. Send it compressed instead?")
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let picked = FilePicking.file(url)
                if let file = picked.file { store.attach(file) }
                else if picked.tooLarge { tooLargeShown = true }
            }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { image in
                takingPhoto = false
                let origin = pickOrigin
                pickOrigin = nil
                if let image, let origin { store.prepare(name: "photo.jpg", kind: .photo, origin: origin, work: FilePicking.work(for: image)) }
            }
            .ignoresSafeArea()
        }
        .alert(Text("This file is larger than 50 MB and cannot be sent."), isPresented: $tooLargeShown) {
            Button("OK", role: .cancel) { }
        }
        .alert(Text("Briglia may not use the microphone. You can allow it in Settings."), isPresented: $microphoneRefused) {
            Button("OK", role: .cancel) { }
        }
        .onAppear(perform: applyRoute)
    }

    /// The Files picker; in the laboratory (DEBUG, `-labPickFile <path>`)
    /// that file is chosen instead (the system's picker runs outside the
    /// app, where an interface test cannot reliably reach).
    private func chooseFile() {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "labPickFile") {
            let picked = FilePicking.file(URL(fileURLWithPath: path))
            if let file = picked.file { store.attach(file) } else { tooLargeShown = picked.tooLarge }
            return
        }
        #endif
        choosingFile = true
    }

    /// (Build 5) a recorded voice note waiting for the answer about a file
    /// too large at full quality.
    struct HeldVoice {
        let note: PickedFile?
        let origin: AppStore.VoiceOrigin
    }
    @State private var heldVoice: HeldVoice?
    private var heldVoiceShown: Binding<Bool> {
        Binding(get: { heldVoice != nil }, set: { if !$0 { heldVoice = nil } })
    }

    @State private var tooLargeShown = false
    @State private var microphoneRefused = false
    /// (Media slice) "Send compressed?" for an original over 50 MB.
    @State private var askingCompressed = false
    #if DEBUG
    /// (Media slice) the laboratory's next prepared photo or video: kept for
    /// the process, not by the view (a redrawn chat screen began again at the
    /// first file: found by the laboratory).
    private static var labMediaIndex = 0
    #endif

    /// (Media slice) the photo library; in the laboratory (DEBUG,
    /// `-labPickMedia <path>[,<path>…]`) the next of those files instead.
    private func chooseMedia() {
        #if DEBUG
        if let list = UserDefaults.standard.string(forKey: "labPickMedia") {
            let paths = list.split(separator: ",").map(String.init)
            guard !paths.isEmpty else { return }
            let job = FilePicking.labWork(path: paths[ChatScreen.labMediaIndex % paths.count])
            ChatScreen.labMediaIndex += 1
            store.prepare(name: job.name, kind: job.kind, origin: store.beginPicking(), work: job.work)
            return
        }
        #endif
        pickOrigin = store.beginPicking()
        choosingPhotos = true
    }

    private var refusalShown: Binding<Bool> {
        Binding(get: { store.media.refusal != nil }, set: { if !$0 { store.media.refusal = nil } })
    }

    private var refusalWords: String {
        switch store.media.refusal {
        case .tooLarge?: return L("This photo or video is larger than 50 MB even when compressed, and cannot be sent.")
        case .unreadable?: return L("This photo or video could not be read.")
        case .cancelled?, nil: return ""
        }
    }

    /// The sample data records nothing; the real link layer records a voice
    /// note with the microphone (or, in the laboratory, a prepared file).
    private func startRecording() {
        guard store.isLive else {
            store.isRecording = true
            return
        }
        store.voice.stop()
        Task { @MainActor in
            if await recorder.start() {
                voiceOrigin = store.beginRecording()
                store.isRecording = true
            } else {
                microphoneRefused = true
            }
        }
    }

    private func messageList(_ messages: [ChatMessage]) -> some View {
        ChatHistory(messages: messages, place: store.composerPlace, scrollTo: route.scrollTo)
            .id(store.composerPlace)
    }

    private func applyRoute() {
        switch route.screen {
        case "status", "stopconfirm": sheet = .status
        case "settings": sheet = .settings(route.page)
        case "assistants": sheet = .assistants
        case "recording": store.isRecording = true
        case "typing": store.composerText = L("Also check which one has the longer warranty.")
        default: break
        }
    }
}

// MARK: - Header

struct ChatHeader: View {
    let assistant: Assistant?
    let canSwitch: Bool
    var onTitle: () -> Void
    var onSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onTitle) {
                HStack(spacing: 10) {
                    Avatar(accent: assistant?.accent ?? .chestnut, size: 38)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(assistant?.name ?? "Briglia").font(.headline).foregroundStyle(Palette.ink)
                            if canSwitch {
                                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.inkFaint)
                            }
                        }
                        StateLine(state: assistant?.state ?? .idle)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!canSwitch)
            .accessibilityIdentifier("chat.title")
            Spacer()
            Button(action: onSettings) {
                Image(systemName: "gearshape")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 40, height: 40)
                    .background(Palette.sunken, in: Circle())
            }
            .accessibilityLabel(Text("Settings"))
            .accessibilityIdentifier("chat.settings")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Palette.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 0.5) }
    }
}

struct StateLine: View {
    let state: AssistantState

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption).foregroundStyle(Palette.inkSoft).lineLimit(1)
        }
    }

    private var color: Color {
        switch state {
        case .idle: Palette.ok
        case .working: Palette.chestnut
        case .unknown, .offline, .connecting, .disconnected: Palette.inkFaint
        }
    }

    private var text: LocalizedStringKey {
        switch state {
        case .idle: "Ready"
        case .unknown: "Not known yet"
        case .working: "Working"
        case .offline: "Computer offline"
        case .connecting: "Connecting…"
        case .disconnected: "No longer connected"
        }
    }
}

struct DayLabel: View {
    let text: LocalizedStringKey
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(Palette.inkFaint)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - Above the composer

/// Shown while the assistant works: what it is doing and for how long.
/// A calm row; tapping it opens Status, which is also where Stop lives.
struct ActivityBar: View {
    let name: String
    let step: String
    let since: Date
    let jobs: Int
    var showsElapsed = true
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 11) {
                Circle().fill(Palette.chestnut).frame(width: 9, height: 9)
                    .phaseAnimator([1.0, 0.35]) { dot, level in dot.opacity(level) } animation: { _ in .easeInOut(duration: 0.9) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(step.isEmpty ? L("Working") : step).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(detail).font(.caption).foregroundStyle(Palette.inkSoft).monospacedDigit().lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Palette.inkFaint)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.line, lineWidth: 0.5))
        .accessibilityHint(Text("Opens Status"))
    }

    private var detail: String {
        var parts = showsElapsed ? [elapsed(since: since)] : [L("Working on it.")]
        if jobs > 0 { parts.append(String(format: L("%d in the background"), jobs)) }
        return parts.joined(separator: " · ")
    }
}

/// In place of the composer when the phone is no longer connected to the
/// assistant whose chat is on the screen: the chat stays readable, and a
/// new code from that computer connects the phone again (the chat then
/// goes on below).
struct DisconnectedBar: View {
    let name: String
    var onScan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "link.badge.plus").font(.subheadline).foregroundStyle(Palette.inkSoft)
                Text(String(format: L("This phone is no longer connected to %@. You can still read the chat."), name))
                    .font(.footnote)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            Button(action: onScan) {
                Label("Scan a new code", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("chat.scan")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Palette.sunken, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.disconnected")
    }
}

struct OfflineBanner: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "wifi.slash").font(.subheadline).foregroundStyle(Palette.warn)
            Text("Your computer can't be reached. Messages wait here and are sent when it's back.")
                .font(.footnote)
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Palette.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Composer

struct Composer: View {
    @Binding var text: String
    let name: String
    var hasFiles = false
    /// (Media slice) a photo or a video is still being prepared: Send waits.
    var isPreparing = false
    var canTakePhoto = false
    var onSend: () -> Void
    var onRecord: () -> Void
    var onLibrary: () -> Void = { }
    var onCamera: () -> Void = { }
    var onFile: () -> Void = { }
    @FocusState private var focused: Bool

    private var hasText: Bool { hasFiles || isPreparing || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// (Build 5, owner request of 2026-12-06) the microphone stays beside
    /// Send while files are in the composer: a voice note recorded then goes
    /// with them. With only typed text there is Send alone, as before.
    private var showsMicrophone: Bool { !hasText || hasFiles || isPreparing }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button(action: onLibrary) { Label("Photo library", systemImage: "photo.on.rectangle") }
                if canTakePhoto {
                    Button(action: onCamera) { Label("Take a photo", systemImage: "camera") }
                }
                Button(action: onFile) { Label("Choose a file", systemImage: "folder") }
            } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 44, height: 44)
                    .background(Palette.sunken, in: Circle())
            }
            .accessibilityLabel(Text("Attach"))
            .accessibilityIdentifier("composer.attach")

            HStack(alignment: .bottom, spacing: 4) {
                TextField(String(format: L("Message %@"), name), text: $text, axis: .vertical)
                    .accessibilityIdentifier("composer.text")
                    .lineLimit(1...6)
                    .font(.body)
                    .foregroundStyle(Palette.ink)
                    .focused($focused)
                    .padding(.leading, 16)
                    .padding(.vertical, 11)
                if showsMicrophone {
                    Button(action: onRecord) {
                        Image(systemName: "mic")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 36, height: 36)
                    }
                    .padding(.vertical, 4)
                    .padding(.trailing, hasText ? 0 : 4)
                    // A file still being prepared: the voice note would leave
                    // without it, so it waits as Send does.
                    .disabled(isPreparing)
                    .opacity(isPreparing ? 0.4 : 1)
                    .accessibilityLabel(Text("Record a voice note"))
                    .accessibilityIdentifier("composer.mic")
                }
                if hasText {
                    Button(action: onSend) {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(Palette.onChestnut)
                            .frame(width: 36, height: 36)
                            .background(Palette.chestnut, in: Circle())
                    }
                    .padding(4)
                    .disabled(isPreparing)
                    .opacity(isPreparing ? 0.4 : 1)
                    .accessibilityLabel(Text("Send"))
                }
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        }
    }
}

struct RecordingBar: View {
    /// Seconds added to the clock shown (the sample data's recording seems
    /// under way already; a real one starts at 0:00).
    var offset = 0
    var onCancel: () -> Void
    var onSend: () -> Void
    private let bars: [CGFloat] = [5, 9, 14, 8, 18, 22, 12, 16, 9, 20, 13, 7, 17, 21, 11, 6, 15, 10, 19, 8, 12, 5, 9, 4]
    @State private var start = Date()

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onCancel) {
                Image(systemName: "trash")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Palette.inkSoft)
                    .frame(width: 44, height: 44)
                    .background(Palette.sunken, in: Circle())
            }
            .accessibilityLabel(Text("Discard the recording"))
            HStack(spacing: 10) {
                Circle().fill(Palette.stop).frame(width: 9, height: 9)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = Int(context.date.timeIntervalSince(start)) + offset
                    Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                        .font(.body.monospacedDigit())
                        .foregroundStyle(Palette.ink)
                }
                HStack(spacing: 3) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, height in
                        Capsule().fill(Palette.chestnut.opacity(0.6)).frame(width: 3, height: height)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
                Button(action: onSend) {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.bold))
                        .foregroundStyle(Palette.onChestnut)
                        .frame(width: 36, height: 36)
                        .background(Palette.chestnut, in: Circle())
                }
                .accessibilityLabel(Text("Send the voice note"))
            }
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .frame(minHeight: 44)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        }
    }
}

// MARK: - Empty state

struct EmptyChat: View {
    let name: String
    var onSuggestion: (String) -> Void
    private let suggestions = ["What can you do for me?", "What's on my calendar tomorrow?", "Summarise today's email."]

    /// With the keyboard up there is not room for everything: the picture
    /// goes first, then the suggestions. (Without this the fixed height
    /// pushed the composer under the keyboard.)
    var body: some View {
        ViewThatFits(in: .vertical) {
            content(picture: true, suggestions: true)
            content(picture: false, suggestions: true)
            content(picture: false, suggestions: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(picture: Bool, suggestions showSuggestions: Bool) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: picture ? 20 : 8)
            if picture {
                Image("MascotFull")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 210)
                    .accessibilityHidden(true)
            }
            Text(String(format: L("Say hello to %@"), name))
                .font(.display(.title))
                .foregroundStyle(Palette.ink)
                .padding(.top, picture ? 22 : 0)
            Text("Your assistant works on your computer and answers here. Write, talk, or send a photo or a file.")
                .font(.body)
                .lineSpacing(3)
                .foregroundStyle(Palette.inkSoft)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, 36)
            if showSuggestions {
                VStack(spacing: 8) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button { onSuggestion(L(suggestion)) } label: {
                            Text(LocalizedStringKey(suggestion))
                                .font(.subheadline)
                                .foregroundStyle(Palette.ink)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 40)
                                .background(Palette.surface, in: Capsule())
                                .overlay(Capsule().strokeBorder(Palette.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, picture ? 26 : 16)
            }
            Spacer(minLength: picture ? 20 : 8)
        }
        .frame(maxWidth: .infinity)
    }
}
