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
    private var attached = false
    fileprivate private(set) var tokenOrder = 0
    private var launched = false
    private var ticker: Task<Void, Never>?

    /// Whether this run registers for pushes at all.
    var isActive: Bool { enrollment != nil }

    /// The live link hands over where the push address goes (its host).
    func attach(_ sink: PushAddressSink) {
        guard !attached else { return }
        attached = true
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
                                    tokenGone: { Task { @MainActor in await PushCenter.shared.retryAppleIfNeeded() } })
        startIfReady()
    }

    /// Joining does not ask Apple, tick the worker or start a timer.
    func refreshHosts() {
        guard let enrollment else { return }
        Task { await enrollment.refreshHosts() }
    }

    /// The application finished launching (its delegate). A tap on an alert
    /// that starts the app arrives right after it.
    func launchedApplication() {
        UNUserNotificationCenter.current().delegate = BrigliaAppDelegate.notifications
        launched = true
        startIfReady()
    }

    private func startIfReady() {
        guard launched, enrollment != nil, ticker == nil else { return }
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

    private func retryAppleIfNeeded() async {
        let order = tokenOrder
        guard let enrollment, await enrollment.wantsAppleToken, order == tokenOrder else { return }
        askApple()
    }

    /// The app came to the front. (Codex round 1, R3) Apple is asked for its
    /// token again while none came, or the Worker said the last one is dead
    /// (also after a failed registration with Apple).
    func foreground() {
        guard let enrollment else { return }
        Task {
            await retryAppleIfNeeded()
            await enrollment.tick()
        }
    }

    func tokenArrived(_ token: Data) {
        guard let enrollment else { return }
        tokenOrder += 1
        let order = tokenOrder
        Task { await enrollment.tokenArrived(token, order: order) }
    }

    func registrationFailed(_ error: Error) {
        guard enrollment != nil else { return }
        // Not the error's text: it may name the bundle's entitlements, nothing secret, but not needed.
        Self.log.error("Apple's push registration failed (\((error as NSError).code, privacy: .public))")
    }

    /// A background push. True: it carried the Worker's nonce and a
    /// capability came of it.
    func received(nonce: String?, order: Int) async -> Bool {
        guard let enrollment, let nonce, order == tokenOrder else { return false }
        return await enrollment.nonceArrived(nonce, tokenOrder: order)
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

    /// The route in an alert's payload; nil when it carries none, or not one.
    nonisolated static func route(in userInfo: [AnyHashable: Any]) -> PushRoute? {
        ((userInfo["briglia"] as? [String: Any])?["route"] as? String).flatMap(PushRoute.init)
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
    static let notifications = AlertNotifications()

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
        let order = PushCenter.shared.tokenOrder
        Task { @MainActor in
            let took = await PushCenter.shared.received(nonce: nonce, order: order)
            completionHandler(took ? .newData : .noData)
        }
    }
}

/// The Worker's "New message" alerts. While the app is in front its chat
/// shows what arrives: none is shown over it. A tap on one opens its chat.
final class AlertNotifications: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let route = PushCenter.route(in: response.notification.request.content.userInfo)
        let time = ContinuousClock().now
        Task { @MainActor in NotificationTap.shared.tapped(route, at: time) }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
