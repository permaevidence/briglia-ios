import SwiftUI

/// Opens a given screen and state directly, for screenshots and review:
///   -screen welcome|scanner|paired|chat|empty|typing|recording|status|stopconfirm|settings|assistants
///   -state idle|working|offline      -scrollTo <message index>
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
    @State private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    private let live: LiveLink?

    init() {
        // (Media slice) what a photo or video job interrupted by a crash left
        // in the scratch folder: before any job can begin.
        MediaScratch.sweep()
        // (Media slice) and the named copies a viewer or Quick Look was given.
        NamedCopies.sweep()
        #if DEBUG
        // The sample data: a debug build with `-link demo` only.
        let route = DebugRoute.current
        if !route.live {
            live = nil
            let fresh = (route.page ?? "").hasPrefix("add") || (route.page ?? "").hasPrefix("chatgpt")
            let link = MockLink(scenario: route.scenario, freshProviders: fresh)
            if UserDefaults.standard.bool(forKey: "pending") { link.showWaitingChange() }
            _store = State(initialValue: AppStore(link: link))
            return
        }
        #endif
        do {
            // The real link layer (TestFlight prep: the default; a release
            // build has no other).
            let link = LiveLink(deviceName: UIDevice.current.name)
            #if DEBUG
            if let code = UserDefaults.standard.string(forKey: "pairCode") { link.pairForTesting(code: code) }
            #endif
            live = link
            // (Build 5) "Add to Briglia": told when the extension staged something.
            StagedSignal.listen()
            // (Build 5) the extra time behind, from the system.
            link.backgroundFlush = BackgroundFlush(system: .application)
            // (Push slice) a build without a push service: nothing happens.
            link.attachPushService()
            let appStore = AppStore(link: link, isLive: true)
            // (Build 5, Codex round 3) a voice note being encoded after Send.
            link.sendsPreparing = { [weak appStore] in (appStore?.sendsPreparing ?? 0) > 0 }
            _store = State(initialValue: appStore)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(route: route)
                .environment(store)
                .tint(Palette.chestnut)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        live?.foreground()
                        PushCenter.shared.foreground()
                    }
                    // (Engine-sync slice) the computer's wake-up rule reads it.
                    if phase == .background { live?.background() }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    let route: DebugRoute
    @State private var scanning = false
    @State private var justPaired = false
    /// (Build 5) what could not be added of what was shared.
    @State private var shareProblem: String?
    /// (Build 5, Codex round 1, finding 3) files opened in Briglia before the
    /// link had read its storage (a cold launch): kept until it has.
    @State private var waitingOpens: [URL] = []

    /// (Build 5) changes whenever the connected assistants or their chats do.
    private var shareTargetsKey: String {
        // (Codex round 1, finding 3) the assistant on the screen too: choosing
        // the paired one takes in what waits for it.
        (store.stateKnown ? "known:" : "unknown:") + store.currentID + ":"
            + store.assistants.filter { !$0.state.isDisconnected }.map { store.place(of: $0.id) + "=" + $0.name }.joined(separator: ",")
    }

    /// (Build 5) only in front, on the real link, with a chat to take it.
    private func takeShared() {
        guard scenePhase == .active, store.isLive, chatShown else { return }
        say(ShareIntake.takeIn(store: store, root: SharedStaging.root()))
    }

    private func say(_ report: ShareIntake.Report) {
        if report.notAdded > 0 {
            shareProblem = L("Only 10 files can go in one message. Some of what you shared was not added.")
        } else if report.refused > 0 {
            shareProblem = L("A file you shared could not be added: it is larger than 50 MB or could not be read.")
        }
    }

    /// Files opened in Briglia that waited for the link (finding 3).
    private func openWaiting() {
        guard store.stateKnown, !waitingOpens.isEmpty else { return }
        let urls = waitingOpens
        waitingOpens = []
        for url in urls { opened(url) }
    }

    private func opened(_ url: URL) {
        guard store.isLive else { return }
        if url.isFileURL {
            // A cold launch: the link has not read its storage yet, so whether
            // there is a pairing is not known. The file waits, untouched.
            guard store.stateKnown else {
                waitingOpens.append(url)
                return
            }
            guard store.current.map({ !$0.state.isDisconnected }) == true else {
                if url.path.contains("/Documents/Inbox/") { try? FileManager.default.removeItem(at: url) }
                shareProblem = L("Connect Briglia to your computer first, then share the file again.")
                return
            }
            var report = ShareIntake.Report()
            switch ShareIntake.open(fileAt: url, store: store) {
            case .added: report.files = 1
            case .full: report.notAdded = 1
            case .refused: report.refused = 1
            }
            say(report)
            return
        }
        // (Build 5) no link of Briglia's own is opened: the share
        // extension does not open the app. Nothing else is taken.
    }

    /// (Push slice) the chat of a pairing on the real link is on the screen.
    private var chatShown: Bool {
        store.isLive && store.isPaired && route.screen != "paired" && route.screen != "scanner"
            && !(justPaired && store.hasConnection)
    }

    var body: some View {
        Group {
            if route.screen == "scanner" {
                ScannerScreen(onDone: { _ in })
            } else if route.screen == "paired" || (justPaired && store.hasConnection) {
                PairedScreen(onStart: { justPaired = false })
            } else if store.isPaired, route.screen != "paired" {
                // Connected, or a chat the phone keeps of an assistant it
                // is no longer connected to (read-only).
                ChatScreen(route: route, onPaired: { justPaired = true })
            } else {
                WelcomeScreen(onScan: { scanning = true },
                              // The demo is the sample data's. On the real link
                              // layer nothing is paired without a code.
                              onDemo: store.isLive ? nil : { store.pair(code: "demo") { _ in justPaired = store.isPaired } },
                              // (Only when the screen it was made on is gone:
                              // that screen says it itself while it is up.)
                              notice: scanning ? nil : store.pairingRemoved)
                    .fullScreenCover(isPresented: $scanning) {
                        ScannerScreen(onDone: { paired in
                            scanning = false
                            justPaired = paired && store.hasConnection
                        })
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
            if phase == .active { takeShared() }
        }
        .onReceive(NotificationCenter.default.publisher(for: StagedSignal.arrived)) { _ in takeShared() }
        // (Build 5) a file another app opens in Briglia ("Open in Briglia").
        .onOpenURL { url in opened(url) }
        .alert(shareProblem ?? "", isPresented: Binding(get: { shareProblem != nil }, set: { if !$0 { shareProblem = nil } })) {
            Button("OK") { shareProblem = nil }
        }
        // Something the user asked for and that was not done ("forget",
        // "delete this chat"): said in plain words, whatever screen is up.
        .alert(store.notice ?? "", isPresented: Binding(get: { store.notice != nil }, set: { if !$0 { store.dismissNotice() } })) {
            Button("OK") { store.dismissNotice() }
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
