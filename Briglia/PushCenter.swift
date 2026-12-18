import os
import UIKit
import UserNotifications

/// (Push slice) the app's end of Apple's push service: the device token, the
/// Worker's background push with its nonce, and the permission to show the
/// Worker's "New message" alerts. The registration itself is
/// `PushEnrollment`'s (link layer, tested with a fake Worker).
///
/// Nothing at all happens in a build without a push service (the build
/// setting `BRIGLIA_PUSH_SERVICE` is empty: the default), nor when the live
/// link did not attach (sample data; the laboratory's made-up token in a
/// debug build for the simulator).
///
/// What iOS does when the user does not allow notifications: the device
/// token is issued all the same, and the Worker's background push (its
/// nonce) still comes (it never needs the permission, though iOS may hold
/// it back for a while, and never delivers it to an app the user swiped
/// away), so the phone still registers with its assistant. The Worker's
/// alert pushes ("New message") then reach the phone and are not shown at
/// all (no banner, no sound, nothing in Notification Center); the messages
/// arrive when the app is opened.
@MainActor
final class PushCenter {
    static let shared = PushCenter()
    private static let log = Logger(subsystem: "com.permaevidence.briglia", category: "push")

    private var enrollment: PushEnrollment?
    private var launched = false
    private var ticker: Task<Void, Never>?

    /// Whether this run registers for pushes at all.
    var isActive: Bool { enrollment != nil }

    /// The live link hands over where the push address goes (its host).
    func attach(_ sink: PushAddressSink) {
        guard enrollment == nil else { return }
        guard let service = PushService.from(info: Bundle.main.infoDictionary) else {
            Self.log.notice("no push service in this build")
            return
        }
        let store: any PushEnrollmentStore
        if let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            store = FilePushEnrollmentStore(directory: base.appendingPathComponent("Push", isDirectory: true))
        } else {
            store = UnavailablePushEnrollmentStore()
        }
        enrollment = PushEnrollment(service: service, worker: URLSessionPushWorker(service: service), store: store,
                                    now: { Date() }, sink: sink,
                                    tokenGone: { Task { @MainActor in PushCenter.shared.askApple() } })
        startIfReady()
    }

    /// The application finished launching (its delegate).
    func launchedApplication() {
        launched = true
        startIfReady()
    }

    private func startIfReady() {
        guard launched, enrollment != nil, ticker == nil else { return }
        UNUserNotificationCenter.current().delegate = BrigliaAppDelegate.notifications
        askApple()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                await self?.enrollment?.tick()
            }
        }
    }

    /// Apple's token, asked for (at the start, and when the Worker says Apple
    /// called the token dead): the one place this build asks.
    private func askApple() {
        guard enrollment != nil else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// The app came to the front. (Codex round 1, R3) Apple is asked for its
    /// token again while none came, or the Worker said the last one is dead
    /// (also after a failed registration with Apple).
    func foreground() {
        guard let enrollment else { return }
        Task {
            if await enrollment.wantsAppleToken { askApple() }
            await enrollment.tick()
        }
    }

    func tokenArrived(_ token: Data) {
        guard let enrollment else { return }
        Task { await enrollment.tokenArrived(token) }
    }

    func registrationFailed(_ error: Error) {
        guard enrollment != nil else { return }
        // Not the error's text: it may name the bundle's entitlements, nothing secret, but not needed.
        Self.log.error("Apple's push registration failed (\((error as NSError).code, privacy: .public))")
    }

    /// A background push. True: it carried the Worker's nonce and a
    /// capability came of it.
    func received(nonce: String?) async -> Bool {
        guard let enrollment, let nonce else { return false }
        return await enrollment.nonceArrived(nonce)
    }

    /// Asks once whether the Worker's alerts may be shown: when the chat of
    /// a pairing is first on the screen (after pairing, or at a launch that
    /// finds one), never at the first launch. Not in the simulator (no push
    /// entitlement there: it never registers).
    func askForAlertsIfUndecided() {
        #if targetEnvironment(simulator)
        #if DEBUG
        // (Build 6 laboratory) the "New message" alert of a notification scene.
        if UserDefaults.standard.bool(forKey: "labAskAlerts") {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        #endif
        return
        #else
        guard isActive else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
        #endif
    }

    /// The Worker's nonce in a background push's payload.
    nonisolated static func nonce(in userInfo: [AnyHashable: Any]) -> String? {
        (userInfo["briglia"] as? [String: Any])?["nonce"] as? String
    }
}

/// A store for when Application Support cannot be found: nothing kept,
/// every launch registers again.
private struct UnavailablePushEnrollmentStore: PushEnrollmentStore {
    func load() -> Stored<PushEnrollmentRecord> { .unreadable }
    func save(_ record: PushEnrollmentRecord) throws { throw DurableFile.Failure(step: "directory", code: ENOENT) }
}

/// The application's delegate: Apple's push callbacks, nothing else.
final class BrigliaAppDelegate: NSObject, UIApplicationDelegate {
    static let notifications = ForegroundNotifications()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        PushCenter.shared.launchedApplication()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushCenter.shared.tokenArrived(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushCenter.shared.registrationFailed(error)
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        let nonce = PushCenter.nonce(in: userInfo)
        Task { @MainActor in
            let took = await PushCenter.shared.received(nonce: nonce)
            completionHandler(took ? .newData : .noData)
        }
    }
}

/// While the app is in front its chat shows what arrives: the Worker's
/// "New message" is not shown over it.
final class ForegroundNotifications: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
