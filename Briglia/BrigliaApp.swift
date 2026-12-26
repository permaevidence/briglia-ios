import SwiftUI

/// Opens a given screen and state directly, for screenshots and review:
///   -screen welcome|scanner|paired|chat|empty|typing|recording|status|stopconfirm|settings|assistants
///   -state idle|working|offline      -scrollTo <message index>
///   -computers one|several|two|… (`SampleComputers`): with their assistants
///   -page status|model|memory|… (any SettingsPage), or a review state of the
///   provider flow: addprovider|addkey|addkeychecking|addkeyfailed|addmodel|
///   chatgpt|chatgptwaiting|addserver|providerdetail
///
/// (TestFlight prep) The app runs on the real link layer (BrigliaLink,
/// relays, Keychain, the chat on the phone): with nothing paired it opens on
/// the pairing screen. The sample data (screenshots, review) exists only in
/// a debug build, and only with `-link demo`; a release build reads none of
/// these arguments (`current`). Pairing is the scanner's (the camera, or the
/// code pasted as text). A debug build also takes a pairing code from
/// `-pairCode <briglia://pair?...>`: a test-only shortcut, compiled out of
/// release builds.
struct DebugRoute {
    var screen: String
    var state: String
    var page: String?
    var scrollTo: Int?
    var live = false
    #if DEBUG
    /// The test-only pairing shortcut: it does not exist in a release build.
    var pairCode: String?
    #endif

    static let current: DebugRoute = {
        #if DEBUG
        let defaults = UserDefaults.standard
        let initialScreen = defaults.string(forKey: "demoUpdate") == nil ? "" : "chat"
        return DebugRoute(screen: defaults.string(forKey: "screen") ?? initialScreen,
                          state: defaults.string(forKey: "state") ?? "idle",
                          page: defaults.string(forKey: "page"),
                          scrollTo: defaults.object(forKey: "scrollTo") as? Int ?? Int(defaults.string(forKey: "scrollTo") ?? ""),
                          live: defaults.string(forKey: "link") != "demo")
        #else
        // A release build: the real link, no review route, whatever the
        // launch arguments say.
        return DebugRoute(screen: "", state: "idle", page: nil, scrollTo: nil, live: true)
        #endif
    }()

    var scenario: MockLink.Scenario {
        switch screen {
        case "", "welcome", "scanner": return .unpaired
        case "empty", "paired": return .empty
        default: return MockLink.Scenario(rawValue: state) ?? .idle
        }
    }
}

@main
struct BrigliaApp: App {
    /// (Push slice) Apple's push callbacks (`PushCenter.swift`).
    @UIApplicationDelegateAdaptor(BrigliaAppDelegate.self) private var appDelegate
    private let route = DebugRoute.current
    @Environment(\.scenePhase) private var scenePhase
    private enum Launch {
        case checking
        case installed(AppStore, AssistantLinkRouter?)
    }
    @State private var launch: Launch = .checking

    // Keep the store, its consent gate and the router together across scene
    // creation. A later scene must not replace the router's change observer.
    // The joint tests act on this same store.
    @MainActor static let installation: (AssistantLinkRouter, AppStore) = {
        let consent = ScannerConsent()
        weak var owner: AppStore?
        let router = AssistantLinkRouter.application(
            deviceName: UIDevice.current.name, consent: consent.consume,
            sendsPreparing: { (owner?.sendsPreparing ?? 0) > 0 }, scanner: consent)
        let store = AppStore(link: router, isLive: true, scannerConsent: consent, memory: .standard)
        owner = store
        StagedSignal.listen()
        NotificationTap.shared.follow(store)
        router.connectPushService()
        router.startAppEnrollment()
        return (router, store)
    }()

    private static let mediaStartup = Task.detached(priority: .userInitiated) { prepareMedia() }

    nonisolated private static func prepareMedia() {
        // (Media slice) what a photo or video job interrupted by a crash left
        // in the scratch folder: before any job can begin.
        MediaScratch.sweep()
        // (Media slice) and the named copies a viewer or Quick Look was given.
        NamedCopies.sweep()
    }

    @MainActor private func selectLaunch() async {
        await Self.mediaStartup.value
        guard !Task.isCancelled, case .checking = launch else { return }
        #if DEBUG
        // The sample data: a debug build with `-link demo` only.
        if !route.live {
            if let store = SampleComputers.store() {
                launch = .installed(store, store.scannerRouter)
                return
            }
            let fresh = (route.page ?? "").hasPrefix("add") || (route.page ?? "").hasPrefix("chatgpt")
            let link = MockLink(scenario: route.scenario, freshProviders: fresh)
            if UserDefaults.standard.bool(forKey: "pending") { link.showWaitingChange() }
            launch = .installed(AppStore(link: link), nil)
            return
        }
        #endif
        let (router, store) = Self.installation
        launch = .installed(store, router)
    }

    var body: some Scene {
        WindowGroup {
            LaunchWindow(route: route, launch: launch, scenePhase: scenePhase, select: selectLaunch)
                .tint(Palette.chestnut)
        }
    }

    // Keep cold file opens with their window until there is a destination.
    @MainActor
    private struct LaunchWindow: View {
        let route: DebugRoute
        let launch: Launch
        let scenePhase: ScenePhase
        let select: @MainActor () async -> Void
        @State private var pending: [URL] = []

        var body: some View {
            switch launch {
            case .checking:
                ProgressView("Opening Briglia…")
                    .onOpenURL { if $0.isFileURL { pending.append($0) } }
                    .task { await select() }
            case .installed(let store, let live):
                RootView(route: route, pending: $pending)
                    .environment(store)
                    .onAppear {
                        if scenePhase == .background { live?.background() }
                    }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active {
                            live?.foreground()
                            PushCenter.shared.foreground()
                        }
                        // (Engine-sync slice) the computer's wake-up rule reads it.
                        if phase == .background {
                            store.scannerConsent?.active?.close()
                            live?.background()
                        }
                    }
            }
        }
    }
}

@MainActor
struct RootView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    let route: DebugRoute
    private struct Scan: Identifiable { let id = UUID() }
    @State private var scan: Scan?
    @State private var justPaired: AssistantTarget?
    /// (Build 5) what could not be added of what was shared.
    @State private var shareProblem: String?
    @Binding private var pending: [URL]
    @State private var waitingOpens = DirectOpens()
    @State private var inFrontSince = ContinuousClock().now

    init(route: DebugRoute, pending: Binding<[URL]> = .constant([])) {
        self.route = route
        _pending = pending
    }

    private var shareTargetsKey: ShareIntake.TargetsKey { .init(store) }

    private var canOpen: Bool {
        scenePhase == .active && store.isLive && scan == nil && !showingPairing
            && route.screen != "scanner" && route.screen != "paired"
            && store.voiceOrigin == nil && !store.isRecording && store.pairing == nil
            && store.scannerConsent?.active?.asking != true && store.notice == nil && shareProblem == nil
    }

    /// (Build 5) only in front, on the real link, with a chat to take it.
    private func takeShared() {
        guard scenePhase == .active, store.isLive, chatShown else { return }
        // What was shared to another chat opens that chat: only on coming to
        // the front, and never over a sheet, a question or a tapped alert.
        if canOpen, inFrontSince.duration(to: .now) < .seconds(10), nothingPresented, !NotificationTap.shared.isWaiting,
           let chat = ShareIntake.waitingChat(store: store, root: SharedStaging.root()) {
            store.selectChat(chat)
        }
        say(ShareIntake.takeIn(store: store, root: SharedStaging.root()))
    }

    private var nothingPresented: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .allSatisfy { $0.keyWindow?.rootViewController?.presentedViewController == nil }
    }

    private func say(_ report: ShareIntake.Report) {
        if report.notAdded > 0 {
            shareProblem = L("Only 10 files can go in one message. Some of what you shared was not added.")
        } else if report.refused > 0 {
            shareProblem = L("A file you shared could not be added: it is larger than 50 MB or could not be read.")
        }
    }

    private func openWaiting() {
        // Even while inactive, pin the first roster for pending files.
        waitingOpens.advance(store: store, root: SharedStaging.root(), active: canOpen)
    }

    private func opened(_ url: URL) {
        guard store.isLive, url.isFileURL else { return }
        waitingOpens.receive(url, store: store, root: SharedStaging.root())
        openWaiting()
    }

    /// (Push slice) the chat of a pairing on the real link is on the screen.
    private var chatShown: Bool {
        store.isLive && store.isPaired && route.screen != "paired" && route.screen != "scanner"
            && scan == nil && !showingPairing
    }

    private var showingPairing: Bool {
        justPaired != nil && justPaired == store.target && store.current?.state.isDisconnected == false
    }

    var body: some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: StagedSignal.arrived)) { _ in takeShared() }
            .onAppear {
                guard !pending.isEmpty else { return }
                for url in pending { opened(url) }
                pending.removeAll()
            }
            .onOpenURL { url in opened(url) }
    }

    private var content: some View {
        Group {
            if route.screen == "scanner" {
                ScannerScreen(onDone: { _ in })
            } else if route.screen == "paired" || showingPairing {
                PairedScreen(onStart: { justPaired = nil })
            } else if store.isPaired, scan == nil {
                // Connected, or a chat the phone keeps of an assistant it
                // is no longer connected to (read-only).
                ChatScreen(route: route, onPaired: { justPaired = store.target },
                           navigation: AssistantNavigation(computers: { store.pairedComputers }))
            } else {
                WelcomeScreen(onScan: { if scan == nil { scan = Scan() } },
                              // The demo is the sample data's. On the real link
                              // layer nothing is paired without a code.
                              onDemo: store.isLive ? nil : { store.pair(code: "demo") { _ in justPaired = store.target } },
                              // (Only when the screen it was made on is gone:
                              // that screen says it itself while it is up.)
                              notice: scan == nil ? store.pairingRemoved : nil)
                    .fullScreenCover(item: $scan) { session in
                        ScannerScreen(isCurrent: { scan?.id == session.id }, onDone: { paired in
                            guard scan?.id == session.id else { return }
                            scan = nil
                            justPaired = paired ? store.target : nil
                        }).id(session.id)
                    }
            }
        }
        // (Push slice) whether the Worker's alerts may be shown is asked when
        // a pairing's chat is first on the screen, never at the first launch.
        .onChange(of: chatShown, initial: true) { _, shown in
            if shown { PushCenter.shared.askForAlertsIfUndecided() }
            // (Build 5, Codex round 2) a chat that comes on the screen (Start
            // after pairing) takes in what waits for it.
            if shown { takeShared() }
        }
        // (Build 5) "Add to Briglia": where items may be staged, kept current;
        // what was staged for the chat on the screen goes into its composer
        // whenever the app is in front (and at once when the extension says
        // it staged something while the app is running).
        .onChange(of: shareTargetsKey, initial: true) { _, _ in
            ShareIntake.publishTargets(store: store, root: SharedStaging.root())
            takeShared()
            openWaiting()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                inFrontSince = ContinuousClock().now
                takeShared()
            }
        }
        // Keep the chooser in this scene, behind any existing sheet or
        // camera cover. It never replaces a settings or scanner presenter.
        .onChange(of: canOpen) { _, _ in openWaiting() }
        .onChange(of: waitingOpens.change) { _, _ in openWaiting() }
        .overlay {
            if canOpen, let prompt = waitingOpens.prompt {
                OpenFilePrompt(prompt: prompt, fileNumber: waitingOpens.fileNumber, choose: { choice in
                    guard canOpen else { return }
                    waitingOpens.choose(choice, from: prompt.id, store: store)
                }, retry: {
                    if waitingOpens.prompt?.id == prompt.id { openWaiting() }
                }, dismiss: { waitingOpens.dismiss(prompt.id) }).id(prompt.id)
            }
        }
        .alert(shareProblem ?? "", isPresented: Binding(get: { shareProblem != nil }, set: { if !$0 { shareProblem = nil } })) {
            Button("OK") { shareProblem = nil }
        }
        // Something the user asked for and that was not done ("forget",
        // "delete this chat"): said in plain words, whatever screen is up.
        .alert(store.notice ?? "", isPresented: Binding(get: { store.notice != nil }, set: { if !$0 { store.dismissNotice() } })) {
            if let chat = store.unreadableChat, let router = store.scannerRouter {
                Button("Try again") { Task { await router.retryUnreadable() } }
                Button("Forget and delete", role: .destructive) { Task { await router.forgetUnreadable(chat) } }
                Button("Not now", role: .cancel) { store.dismissNotice() }
            } else {
                Button("OK") { store.dismissNotice() }
            }
        } message: {
            if let chat = store.unreadableChat { Text(verbatim: explanation(chat)) }
        }
    }

    /// What is lost by giving up a chat that can't be opened, and what isn't.
    private func explanation(_ chat: LinkSlot) -> String {
        // One that a connected computer lists. Only a new scan of that
        // computer brings it back.
        if let name = store.scannerRouter?.nameOfUnreadable(chat) {
            return String(format: L("If this keeps happening, you can forget %@. Its chat is deleted from this iPhone for good. Nothing is deleted on your computer, which still lists this iPhone. To connect it again, remove the computer from this iPhone and scan its code."),
                          PairingScanner.displayName(name))
        }
        return L("If this keeps happening, you can forget the connection that can't be opened. Its chats are deleted from this iPhone for good. Nothing is deleted on your computer, which still lists this iPhone. Then you can scan the computer's code again.")
    }
}

private struct OpenFilePrompt: View {
    let prompt: DirectOpens.Prompt
    let fileNumber: String?
    let choose: (SharedStaging.Choice) -> Void
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        if prompt.content == .preparing {
            VStack {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Preparing the file…")
                    Spacer()
                    Button("Cancel", role: .cancel, action: dismiss)
                }
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
                Spacer()
            }
        } else {
            dialog
        }
    }

    private var dialog: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea().onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            VStack(spacing: 16) {
                switch prompt.content {
                case .choose(let choices):
                    Text("Add file to a chat").font(.headline)
                    if let fileNumber { Text(verbatim: fileNumber).font(.subheadline) }
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(choices) { choice in
                                Button {
                                    choose(choice)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: choice.name).font(.body.weight(.medium))
                                        Text(verbatim: choice.computer).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Divider()
                            }
                        }
                    }
                    .frame(maxHeight: 420)
                    Button("Cancel", role: .cancel, action: dismiss)
                case .waiting:
                    Text("Waiting for the chat list…")
                    Button("Try again", action: retry)
                    Button("Cancel", role: .cancel, action: dismiss)
                case .preparing: EmptyView()
                case .problem(let message):
                    Text(verbatim: message)
                    Button("OK", action: dismiss)
                }
            }
            .padding(20)
            .frame(maxWidth: 380)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
            .padding(24)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, dismiss)
        }
    }
}

extension BackgroundFlush.System {
    /// (Build 5) the system's finite-length background task.
    @MainActor static var application: BackgroundFlush.System {
        BackgroundFlush.System(
            begin: { expiry in
                let id = UIApplication.shared.beginBackgroundTask(withName: "Briglia: send and close") {
                    MainActor.assumeIsolated { expiry() }
                }
                return id == .invalid ? nil : id.rawValue
            },
            end: { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: $0)) },
            remaining: { UIApplication.shared.backgroundTimeRemaining })
    }
}

/// (Build 5) the share extension's Darwin notification (`SharedStaging`),
/// turned into an ordinary notification on the main thread.
enum StagedSignal {
    static let arrived = Notification.Name("BrigliaStagedSignal")

    static func listen() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(center, nil, { _, _, _, _, _ in
            DispatchQueue.main.async { NotificationCenter.default.post(name: StagedSignal.arrived, object: nil) }
        }, SharedStaging.stagedNotification as CFString, nil, .deliverImmediately)
    }
}
