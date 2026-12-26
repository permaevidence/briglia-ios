import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Destinations offered by the AI capsule.
enum ChatSheet {
    case ai(AIChatPresentation), aiProvider(AIChatAnchor)
}

@MainActor
struct ChatScreen: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct Drawer {
        let id = UUID()
        let origin: ChatOrigin
    }
    @State private var drawer: Drawer?
    @State private var closingDrawer = false
    @State private var presentation = ChatPresentation()
    @FocusState private var composing: Bool
    /// (Fifth slice) the pickers of the + menu, and the voice recorder.
    @State private var choosingPhotos = false
    @State private var photoOrigin = ""
    @State private var fileOrigin = ""
    @State private var cameraOrigin = ""
    @State private var choosingFile = false
    @State private var takingPhoto = false
    @State private var recorder = VoiceRecorder()
    /// (Media slice) a recording being encoded (Send pressed): a second
    /// press sends nothing more.
    @State private var encodingVoice = false
    @State private var requestingMicrophone = false
    @State private var voiceOrigin: AppStore.VoiceOrigin?
    let route: DebugRoute
    /// The scanner accepted and selected a new pairing from this screen.
    var onPaired: () -> Void = { }
    var navigation = AssistantNavigation()

    private var panel: AssistantPanel {
        AssistantPanel(assistants: store.assistants, selected: store.target, computers: navigation.computers())
    }

    private var canScan: Bool {
        store.canOpenScanner && unobstructed && !closingDrawer
    }

    private var unobstructed: Bool {
        scenePhase == .active && clearForSheet
    }

    // A system authentication prompt can make the scene inactive without
    // giving another route ownership of the editor.
    private var clearForSheet: Bool {
        !choosingPhotos && !choosingFile && !takingPhoto &&
            !store.isRecording && store.voiceOrigin == nil &&
            !requestingMicrophone && !encodingVoice && voiceOrigin == nil && heldVoice == nil &&
            compression == nil && !tooLargeShown && !microphoneRefused && store.media.refusal == nil && store.notice == nil
    }

    private var covered: Bool { drawer != nil || closingDrawer }

    private var canNavigate: Bool {
        presentation.page == nil && !choosingPhotos && !choosingFile && !takingPhoto
    }

    private func openDrawer(for origin: ChatOrigin) {
        guard !covered, canNavigate, origin.current(in: store) else { return }
        presentation.interrupt()
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) { drawer = Drawer(origin: origin) }
    }

    private func closeDrawer(_ session: Drawer) {
        guard drawer?.id == session.id else { return }
        // Keep the entire chat shielded until the outgoing panel is gone.
        closingDrawer = true
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2), completionCriteria: .removed) {
            drawer = nil
        } completion: {
            closingDrawer = false
        }
    }

    @ViewBuilder
    private func drawerOverlay(_ snapshot: AssistantPanel) -> some View {
        if let session = drawer {
            let close = { closeDrawer(session) }
            let valid = { drawer?.id == session.id && canNavigate && session.origin.current(in: store) }
            let injected = snapshot.sections.compactMap(\.creation).map { scope in
                (scope, store.aiReport(for: scope.main)?.access)
            }
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
                .transition(.opacity)
            AssistantDrawer(panel: snapshot, close: close, select: { row in
                guard valid(), let target = panel.selection(for: row), store.selectChat(target) else { return }
                close()
            }, create: navigation.newAssistant.map { start in
                { (scope: AssistantPanel.Creation) in
                    guard valid(), panel.permits(scope), let captured = injected.first(where: { $0.0 == scope }),
                          captured.1 == store.aiReport(for: scope.main)?.access,
                          store.captureChat(scope.main.assistant) == scope.main else { return }
                    close()
                    start(scope)
                }
            }, creation: { section in
                navigation.newAssistant == nil ? presentation.drawerAction(section, in: store) : nil
            }, present: { action in
                guard valid(), unobstructed, navigation.newAssistant == nil,
                      presentation.create(action, panel: panel, in: store) else { return }
                close()
            }, obstacle: { AssistantObstacle(creatingOn: $0, in: store) }, enabled: unobstructed, settings: {
                presentation.listedAssistant($0, from: session.origin, in: store)
            }, edit: { scope in
                guard valid(), unobstructed,
                      presentation.editAssistant(scope, in: store, makeFlow: { AssistantSettingsFlow(store: $0) }) else { return }
                close()
            }, editObstacle: { AssistantObstacle(editing: $0, in: store) }, connect: canScan ? {
                guard valid(), canScan else { return }
                close()
                presentation.open(.scanner(UUID()), from: session.origin, in: store)
            } : nil)
            .transition(reduceMotion ? .identity : .move(edge: .leading))
            .zIndex(1)
        }
    }

    /// What is being typed or recorded is not this view's state: the
    /// store (the link behind it) keeps it with the chat it belongs to, so
    /// that it goes when that chat is erased (a wipe on the computer does
    /// not replace this view).
    private func draft(for owner: AssistantTarget?) -> Binding<String> {
        Binding(get: { store.composer(for: owner)?.text ?? "" }, set: { store.compose($0, for: owner) })
    }

    /// Only the chat that owns the microphone can keep the display awake.
    /// Its recording bar can outlive capture while the note is encoded.
    private var activeVoiceID: UUID? {
        guard let voiceOrigin, scenePhase == .active, canNavigate, !covered,
              store.current?.state.isDisconnected == false,
              store.stillRecording(voiceOrigin), store.isRecording else { return nil }
        return voiceOrigin.id
    }

    private func show(_ content: ChatPresentation.Page.Content, from origin: ChatOrigin) {
        guard !covered, canNavigate, scenePhase == .active else { return }
        composing = false
        presentation.open(content, from: origin, in: store)
    }

    @ViewBuilder
    private func presentedSheet(_ item: ChatPresentation.Page) -> some View {
        if presentation.visible(item, in: store) {
            switch item.content {
            case .ai(let context, let request, let row):
                if let anchor = AIChatAnchor(store), anchor.chat == context.source {
                    AIChoiceSheet(chat: .init(anchor: anchor, context: context, request: request,
                                              name: row.name, portrait: row.portrait, accent: row.accent)) {
                        guard !covered, unobstructed else { return }
                        presentation.accounts(context, from: item, in: store)
                    }
                }
            case .creation(_, let model):
                NewAssistantSheet(model, accounts: { context in
                    guard !covered, unobstructed else { return }
                    presentation.accounts(context, from: item, in: store)
                }, onCreated: { result in
                    presentation.created(result, from: item, in: store, allowNavigation: !covered && unobstructed)
                })
            case .assistant(let model):
                AssistantSettingsSheet(model) { presentation.applied($0, editor: model, from: item, in: store) }
            case .status:
                StatusSheet(openSettings: { page in
                    guard !covered, scenePhase == .active else { return }
                    presentation.settings(page.rawValue, from: item, in: store)
                }, askToStop: route.screen == "stopconfirm")
            case .settings(let name):
                settings(name, for: item)
            case .provider(_, let accounts):
                settings(accounts == nil ? "provider" : "accounts", for: item)
            case .scanner(let session):
                ScannerScreen(isCurrent: { presentation.scanning(session, in: store) }, onDone: { paired in
                    // A successful finish has already selected the new row.
                    guard presentation.page?.id == item.id,
                          case .scanner(let current)? = presentation.page?.content, current == session else { return }
                    presentation.dismiss(item)
                    if paired { onPaired() }
                }).id(session)
            }
        }
    }

    private func settings(_ name: String?, for item: ChatPresentation.Page) -> some View {
        SettingsScreen(initialName: name, several: SettingsReach.several(store), presentation: presentation, page: item, canEdit: {
            !covered && !composing && clearForSheet
        }, onAddAssistant: {
            guard !covered, canScan else { return }
            presentation.scan(from: item, in: store)
        })
    }

    private struct ProgressKey: Equatable {
        let operation: String?
        let revision: Int
    }

    private func presenting<Content: View>(_ layout: Content, origin: ChatOrigin) -> some View {
        let item = presentation.page
        let binding = Binding(get: { presentation.page }, set: { value in
            if value == nil, let item { presentation.dismiss(item) }
        })
        let operation = presentation.awaitingChat
        let progress = ProgressKey(operation: operation, revision: operation == nil ? 0 : store.revision)
        return layout
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
                if presentation.hasHandoff { presentation.interrupt() }
            }, including: presentation.hasHandoff ? .all : .subviews)
            .sheet(item: binding, onDismiss: {
                if !unobstructed || covered { presentation.interrupt() }
                presentation.didDismiss(in: store)
            }) { page in
                presentedSheet(page).id(page.id)
            }
            .onChange(of: origin) { _, _ in
                if let drawer, !drawer.origin.current(in: store) { closeDrawer(drawer) }
                presentation.reconcile(in: store)
            }
            .onChange(of: item?.valid(in: store), initial: true) { _, valid in
                if valid == false { presentation.reconcile(in: store) }
            }
            .onChange(of: ObjectIdentifier(store)) { _, _ in presentation.reconcile(in: store) }
            .onChange(of: store.revision) { _, _ in
                if presentation.hasForm { presentation.reconcile(in: store) }
            }
            .onChange(of: covered || composing || !clearForSheet) { _, busy in
                if busy, let item { presentation.invalidateSettings(from: item) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                presentation.settingsActivity(active: false, background: true)
            }
            .onDisappear {
                if let item { presentation.invalidateSettings(from: item) }
            }
            .onChange(of: composing || !unobstructed) { _, busy in
                if busy { presentation.interrupt() }
            }
            .task(id: progress) {
                guard let operation, presentation.awaitingChat == operation else { return }
                guard !covered, canNavigate, unobstructed, !composing else {
                    presentation.interrupt()
                    return
                }
                await presentation.advance(in: store)
            }
    }

    var body: some View {
        let assistant = store.current
        let origin = ChatOrigin(store)
        let owner = origin.chat
        let place = store.composerPlace
        let messages = store.messages
        let snapshot = panel
        let conversation = ZStack {
            Palette.paper.ignoresSafeArea()
            if messages.isEmpty, assistant?.state.isDisconnected == true {
                // A chat the phone keeps of an assistant it is no longer
                // connected to, with nothing in it: nothing to suggest.
                Color.clear
            } else if messages.isEmpty {
                EmptyChat(name: assistant?.name ?? "", portrait: snapshot.current?.portrait) { store.compose($0, for: owner) }
            } else {
                messageList(messages)
                    .scrollDisabled(covered)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                ChatHeader(assistant: assistant, panel: snapshot, covered: covered, onTitle: { openDrawer(for: origin) },
                           onSettings: { show(.settings(nil), from: origin) })
                UpdatePanel(openStatus: { show(.status, from: origin) },
                            inFront: canNavigate && !covered)
                    .id(place)
            }
        }

        let layout = conversation.safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                let halted = snapshot.current.flatMap { $0.state.halted($0.name) }
                if let halted {
                    OfflineBanner(symbol: "power", text: halted.title + ". " + halted.detail)
                } else if let assistant, assistant.state.isOffline { OfflineBanner() }
                if halted == nil, let assistant, case .working(let step, let since) = assistant.state {
                    // On the real link layer `since` is when the computer's
                    // document said "working", not the task's start: no
                    // elapsed time is shown as if it were.
                    ActivityBar(name: assistant.name, step: step, since: since, jobs: store.status.jobs.count,
                                showsElapsed: !store.isRemote, onTap: { show(.status, from: origin) })
                }
                if let assistant, assistant.state.isDisconnected {
                    // The chat can be read; nothing can be written into it.
                    DisconnectedBar(name: assistant.name, canScan: canScan, onScan: {
                        guard !covered, canNavigate, canScan, owner == store.target else { return }
                        show(.scanner(UUID()), from: origin)
                    })
                } else if store.isRecording {
                    let recording = voiceOrigin
                    RecordingBar(offset: store.isLive ? 0 : 7, onCancel: {
                        guard owner == store.target, recording == voiceOrigin else { return }
                        if store.isLive { cancelCapture() } else { store.isRecording = false }
                    }, onSend: {
                        guard owner == store.target, recording == voiceOrigin else { return }
                        if store.isLive {
                            if let recording { encode(recording) }
                        } else { store.sendRecording(nil) }
                    })
                } else {
                    let composer: ComposerState = store.composer
                    let preparing = store.media.items(in: store.composerPlace)
                    if !composer.files.isEmpty || !preparing.isEmpty {
                        AttachmentTray(files: composer.files, preparing: preparing, fullQuality: composer.fullQuality,
                                       onFullQuality: { store.setFullQuality($0, for: owner) },
                                       onRemove: { store.detach($0, for: owner) }, onCancel: { store.media.cancel($0) })
                    }
                    // It stays with the keyboard open: a tap puts the keyboard away.
                    if voiceOrigin == nil, store.voiceOrigin == nil, !requestingMicrophone,
                       !encodingVoice, heldVoice == nil, let row = snapshot.current {
                        AIChoiceCapsule(row: row) { destination in
                            guard unobstructed, origin.current(in: store) else { return }
                            switch destination {
                            case .ai(let page):
                                guard page.anchor.visible(in: store) else { return }
                                show(.ai(page.context, page.request, row), from: origin)
                            case .aiProvider(let anchor):
                                show(.provider(anchor, nil), from: origin)
                            }
                        }
                    }
                    Composer(text: draft(for: owner), name: assistant?.name ?? "", hasFiles: !composer.files.isEmpty,
                             isPreparing: !preparing.isEmpty,
                             canTakePhoto: CameraPicker.isAvailable,
                             onSend: {
                                 presentation.interrupt()
                                 guard let owner, let draft = store.composer(for: owner) else {
                                     store.reportCancellation()
                                     return
                                 }
                                 if draft.fullQualityTooLarge {
                                     compression = Compression(owner: owner, draft: draft)
                                 } else { store.sendComposed(for: owner) }
                             },
                             onRecord: {
                                 guard !covered, canNavigate, origin.current(in: store), store.standsInChat(owner) else { return }
                                 presentation.interrupt()
                                 startRecording()
                             },
                             onLibrary: {
                                 presentation.interrupt()
                                 chooseMedia(in: place)
                             },
                             onCamera: {
                                 presentation.interrupt()
                                 cameraOrigin = place
                                 takingPhoto = true
                             },
                             onFile: {
                                 presentation.interrupt()
                                 chooseFile(in: place)
                             }, focused: $composing)
                        .id(place)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(Palette.paper)
        }
        .allowsHitTesting(!covered)
        .accessibilityHidden(covered)
        .overlay {
            ZStack { drawerOverlay(snapshot) }
        }

        let chat = presenting(layout, origin: origin)

        let chatPlaces: [String] = store.assistants.compactMap { $0.chatTarget?.place }
        let media = chat.photosPicker(
            isPresented: $choosingPhotos, selection: photoSelection(in: photoOrigin),
            maxSelectionCount: PickedFile.maximumCount,
            matching: .any(of: [.images, .videos]), preferredItemEncoding: .current
        )
        .onChange(of: chatPlaces) { _, places in
            store.cancelInvalidMedia()
            if let request = compression, let place = request.owner.place, !places.contains(place) {
                compression = nil
                store.reportCancellation()
            }
        }
        .onChange(of: store.composerPlace) { _, _ in
            // Let preparation and already submitted sends finish for their
            // owner. Never keep a hidden microphone recording another chat:
            // what was said so far waits in the composer of its own chat.
            store.voice.stop()
            if let voiceOrigin, !store.stillRecording(voiceOrigin), !encodingVoice, heldVoice == nil {
                if recorder.startedAt != nil, store.recordingOwner(voiceOrigin) != nil {
                    keep(voiceOrigin)
                } else {
                    cancelCapture()
                    store.reportCancellation()
                }
            }
        }
        .onChange(of: store.voiceOrigin) { _, current in
            if current == nil {
                heldVoice = nil
                if !encodingVoice, voiceOrigin != nil { cancelCapture() }
            }
        }
        // (Media slice) a voice note plays only while its chat is on the
        // screen and its message is in it.
        .onChange(of: VoiceBubble.keys(in: messages)) { _, keys in store.voice.keep(only: keys) }
        .onChange(of: scenePhase, initial: true) { _, phase in
            presentation.settingsActivity(active: phase == .active, background: phase == .background)
            if store.isLive { store.voice.setDisplayActive(phase == .active, timer: .shared) }
            if phase != .active {
                if let drawer { closeDrawer(drawer) }
                presentation.interrupt()
            }
        }
        .onChange(of: activeVoiceID, initial: true) { _, id in
            recorder.display?.setActive(id != nil)
        }
        .onDisappear {
            presentation.interrupt()
            recorder.display?.setActive(false)
            if let voiceOrigin, !encodingVoice, store.recordingOwner(voiceOrigin) == nil {
                cancelCapture()
            }
            store.voice.stop()
        }

        let alerts = media.alert(Text(refusalWords), isPresented: refusalShown) {
            Button("OK", role: .cancel) { }
        }
        // (Build 5) a voice note recorded with a file too large at full quality.
        .alert(Text("Too large at full quality"), isPresented: heldVoiceShown, presenting: heldVoice) { held in
            Button("Send compressed") {
                store.keepWhileOffline(held.note, origin: held.origin)
                store.finishRecording(held.note, origin: held.origin, compressTooLarge: true)
            }
            Button("Send the voice note alone") {
                store.keepWhileOffline(held.note, origin: held.origin)
                store.finishRecording(held.note, origin: held.origin, voiceOnly: true)
            }
        } message: { _ in
            Text("At full quality, a file is larger than 50 MB and cannot be sent. Send it compressed with your voice note, or send the voice note alone?")
        }
        .alert(Text("Too large at full quality"), isPresented: compressionShown, presenting: compression) { request in
            Button("Send compressed") {
                store.sendComposed(for: request.owner, compressTooLarge: true, expected: request.draft)
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("At full quality, a file is larger than 50 MB and cannot be sent. Send it compressed instead?")
        }

        alerts.fileImporter(
            isPresented: $choosingFile, allowedContentTypes: [.item], allowsMultipleSelection: true
        ) { [origin = fileOrigin] result in
            importFiles(result, in: origin)
        }
        .fullScreenCover(isPresented: $takingPhoto) { [origin = cameraOrigin] in
            CameraPicker { image in
                takingPhoto = false
                if let image { store.prepare(name: "photo.jpg", kind: .photo, origin: origin, work: FilePicking.work(for: image)) }
            }
            .ignoresSafeArea()
        }
        .alert(Text("This file is larger than 50 MB and cannot be sent."), isPresented: $tooLargeShown) {
            Button("OK", role: .cancel) { }
        }
        .alert(Text("Briglia may not use the microphone. You can allow it in Settings."), isPresented: $microphoneRefused) {
            Button("Open iPhone Settings") { SystemSettings.open() }
            Button("OK", role: .cancel) { }
        }
        .onAppear(perform: applyRoute)
    }

    private func importFiles(_ result: Result<[URL], Error>, in origin: String) {
        guard case .success(let urls) = result else { return }
        for url in urls {
            let picked = FilePicking.file(url)
            if let file = picked.file { store.attachPrepared(file, place: origin) }
            else if picked.tooLarge { tooLargeShown = true }
        }
    }

    /// The Files picker; in the laboratory (DEBUG, `-labPickFile <path>`)
    /// that file is chosen instead (the system's picker runs outside the
    /// app, where an interface test cannot reliably reach).
    private func chooseFile(in origin: String) {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "labPickFile") {
            let picked = FilePicking.file(URL(fileURLWithPath: path))
            if let file = picked.file { store.attachPrepared(file, place: origin) } else { tooLargeShown = picked.tooLarge }
            return
        }
        #endif
        fileOrigin = origin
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
        Binding(get: { heldVoice.map { store.stillRecording($0.origin) } ?? false },
                set: { if !$0 { heldVoice = nil } })
    }

    @State private var tooLargeShown = false
    @State private var microphoneRefused = false
    /// (Media slice) "Send compressed?" for an original over 50 MB.
    private struct Compression {
        let owner: AssistantTarget
        let draft: ComposerState
    }
    @State private var compression: Compression?
    private var compressionShown: Binding<Bool> {
        Binding(get: { compression != nil && compression?.owner == store.target },
                set: { if !$0 { compression = nil } })
    }
    #if DEBUG
    /// (Media slice) the laboratory's next prepared photo or video: kept for
    /// the process, not by the view (a redrawn chat screen began again at the
    /// first file: found by the laboratory).
    private static var labMediaIndex = 0
    #endif

    /// (Media slice) the photo library; in the laboratory (DEBUG,
    /// `-labPickMedia <path>[,<path>…]`) the next of those files instead.
    private func chooseMedia(in origin: String) {
        #if DEBUG
        if let list = UserDefaults.standard.string(forKey: "labPickMedia") {
            let paths = list.split(separator: ",").map(String.init)
            guard !paths.isEmpty else { return }
            let job = FilePicking.labWork(path: paths[ChatScreen.labMediaIndex % paths.count])
            ChatScreen.labMediaIndex += 1
            store.prepare(name: job.name, kind: job.kind, origin: origin, work: job.work)
            return
        }
        #endif
        photoOrigin = origin
        choosingPhotos = true
    }

    /// The selection belongs to this presentation even if another menu
    /// opens before its callback. Consume the items once, keeping none.
    private func photoSelection(in origin: String) -> Binding<[PhotosPickerItem]> {
        Binding(get: { [] }, set: { items in
            for item in items {
                let job = FilePicking.work(for: item)
                store.prepare(name: job.name, kind: job.kind, origin: origin, work: job.work)
            }
        })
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
        guard !requestingMicrophone, !encodingVoice, heldVoice == nil else { return }
        store.voice.stop()
        let origin = store.beginRecording()
        voiceOrigin = origin
        requestingMicrophone = true
        Task { @MainActor in
            defer { requestingMicrophone = false }
            let started = await recorder.start { store.stillRecording(origin) }
            guard store.stillRecording(origin) else {
                if origin == store.voiceOrigin {
                    cancelCapture()
                    store.reportCancellation()
                } else if started { recorder.discard() }
                return
            }
            if started {
                store.isRecording = true
            } else {
                cancelCapture()
                microphoneRefused = true
            }
        }
    }

    private func cancelCapture() {
        if let voiceOrigin, voiceOrigin == store.voiceOrigin { store.cancelRecording() }
        voiceOrigin = nil
        recorder.discard()
    }

    private func keep(_ origin: AppStore.VoiceOrigin) {
        encodingVoice = true
        store.sendsPreparing += 1
        Task { @MainActor in
            defer {
                encodingVoice = false
                store.sendsPreparing -= 1
            }
            let note = await recorder.finish()
            voiceOrigin = nil
            store.keepRecording(note, origin: origin)
        }
    }

    private func encode(_ origin: AppStore.VoiceOrigin) {
        guard !encodingVoice, store.stillRecording(origin) else { return }
        encodingVoice = true
        store.sendsPreparing += 1
        Task { @MainActor in
            defer {
                encodingVoice = false
                store.sendsPreparing -= 1
            }
            let note = await recorder.finish()
            guard let owner = store.recordingOwner(origin) else { return }
            if note != nil, store.composer(for: owner)?.fullQualityTooLarge == true {
                heldVoice = HeldVoice(note: note, origin: origin)
                return
            }
            voiceOrigin = nil
            store.keepWhileOffline(note, origin: origin)
            store.finishRecording(note, origin: origin)
        }
    }

    private func messageList(_ messages: [ChatMessage]) -> some View {
        ChatHistory(messages: messages, place: store.composerPlace, scrollTo: route.scrollTo)
            .id(store.composerPlace)
    }

    private func applyRoute() {
        switch route.screen {
        case "status", "stopconfirm": presentation.open(.status, from: ChatOrigin(store), in: store)
        case "settings": presentation.open(.settings(route.page), from: ChatOrigin(store), in: store)
        case "assistants": openDrawer(for: ChatOrigin(store))
        case "recording": store.isRecording = true
        case "typing": store.composerText = L("Also check which one has the longer warranty.")
        default: break
        }
    }
}

// MARK: - Header

struct ChatHeader: View {
    let assistant: Assistant?
    let panel: AssistantPanel
    let covered: Bool
    var onTitle: () -> Void
    var onSettings: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTitle) {
                HStack(spacing: 9) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.backward")
                            .font(.body.weight(.semibold))
                            .accessibilityHidden(true)
                        AssistantUnreadBadge(count: panel.otherUnread, otherChats: true)
                    }
                    .frame(minWidth: 32)
                    if !typeSize.isAccessibilitySize {
                        AssistantPortrait(portrait: panel.current?.portrait,
                                          accent: assistant?.accent ?? .chestnut, size: 38,
                                          kept: panel.current?.state == .disconnected)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(panel.current?.name ?? assistant?.name ?? "Briglia")
                            .font(.headline).lineLimit(1)
                        if let computer = panel.subtitle {
                            Text(computer).font(.caption.weight(.medium))
                                .foregroundStyle(Palette.inkSoft).lineLimit(1)
                        }
                        AssistantStateLabel(state: panel.current?.state ?? .unknown, legacyHeader: !panel.listsCurrent)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    }
                }
                .foregroundStyle(Palette.ink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens the assistant list"))
            .accessibilityIdentifier("chat.title")
            .accessibilityFocused($titleFocused)
            .onChange(of: covered) { _, hidden in
                if !hidden { titleFocused = true }
            }
            Spacer(minLength: 0)
            Button(action: onSettings) {
                Image(systemName: "gearshape")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 40, height: 40)
                    .background(Palette.sunken, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Settings"))
            .accessibilityIdentifier("chat.settings")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Palette.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 0.5) }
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
    let canScan: Bool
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
            if canScan {
                Button(action: onScan) {
                    Label("Scan a new code", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("chat.scan")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Palette.sunken, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.disconnected")
    }
}

struct OfflineBanner: View {
    @Environment(AppStore.self) private var store
    var symbol = "wifi.slash"
    /// Nil: the computer can't be reached.
    var text: String?

    var body: some View {
        let text = self.text ?? AssistantObstacle(in: store)?.endedText
            ?? L("Your computer can't be reached. Messages wait here and are sent when it's back.")
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.subheadline).foregroundStyle(Palette.warn).accessibilityHidden(true)
            Text(verbatim: text)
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
    @FocusState.Binding var focused: Bool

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
    let portrait: AssistantPanel.Portrait?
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
                Image(portrait.map { $0 == .bree ? "MascotFull" : $0.still } ?? "MascotFull")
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
