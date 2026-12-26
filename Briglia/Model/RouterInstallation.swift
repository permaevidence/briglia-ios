import BrigliaLink
import Foundation

/// One application lifetime. Never replace a scene's consent gate, host
/// callbacks or router after the first installation.
@MainActor
final class RouterInstallation {
    typealias Router = AssistantLinkRouter
    typealias Factory = @MainActor (ScannerConsent) -> Router.Factory

    private enum State {
        case empty, starting
        case synchronous(Router)
    }
    private var state = State.empty
    private let now: () -> Int64

    init() { now = { Int64(Date().timeIntervalSince1970) } }

    #if BRIGLIA_MODEL_TESTS
    /// Keep scan expiry and enrollment deadlines on the in-memory hosts' clock.
    init(now: @escaping () -> Int64) { self.now = now }
    #endif

    var installed: Router? {
        guard case .synchronous(let router) = state else { return nil }
        return router
    }

    func synchronous(consent: @escaping (PairingOffer) -> Bool, scanner: ScannerConsent?,
                     factory: Factory) -> Router {
        if case .synchronous(let router) = state { return router }
        // The factory asked for the router it is part of.
        guard case .empty = state else { return Router.refusedInstallation() }
        state = .starting
        let scanner = scanner ?? ScannerConsent()
        let router = Router(factory: factory(scanner), now: now, consent: consent, scanner: scanner)
        state = .synchronous(router)
        return router
    }

    func connectPushService(_ router: Router) {
        guard router === installed else { return }
        router.observeActiveOwners()
    }

    func startAppEnrollment(_ router: Router, using wake: @escaping AutomaticEnrollment.Wake) {
        startAutomaticEnrollment(router, firstKeys: true, using: wake)
    }

    /// The router latches both the mode and the wake callback before its
    /// first update, including when that callback reenters this method.
    func startAutomaticEnrollment(_ router: Router, firstKeys: Bool = false,
                                  using wake: @escaping AutomaticEnrollment.Wake) {
        guard router === installed else { return }
        router.observeEnrollment(firstKeys: firstKeys, using: wake)
    }
}
