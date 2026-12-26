import BrigliaLink
import Foundation
import UIKit

extension AssistantLinkRouter {
    // LiveLink.openAdditional owns one host per key. Slot zero also needs
    // a single owner, including if the scene that requested it is rebuilt.
    @MainActor private static let installation = RouterInstallation()

    /// Use in place of constructing a standalone LiveLink. The first call
    /// installs the app-lifetime hooks. Push still needs an explicit start.
    /// Reentry returns an unavailable link with installationRefused set,
    /// never another writer or a partial owner.
    @MainActor
    static func application(deviceName: String,
                            consent: @escaping (PairingOffer) -> Bool = { _ in false },
                            sendsPreparing: @escaping @MainActor () -> Bool = { false },
                            scanner: ScannerConsent? = nil) -> AssistantLinkRouter {
        installation.synchronous(consent: consent, scanner: scanner) { scanner in
            applicationFactory(deviceName: deviceName, sendsPreparing: sendsPreparing, scanner: scanner)
        }
    }

    @MainActor
    private static func applicationFactory(deviceName: String, sendsPreparing: @escaping @MainActor () -> Bool,
                                           scanner: ScannerConsent) -> Factory {
        let hosts = PushHosts()
        return Factory(
            slots: { try LinkSlotFactory.application().slots() },
            open: { slot in
                let link: LiveLink
                switch slot {
                case .legacy:
                    // Keep a preparation failure retryable. The standalone
                    // initializer substitutes a permanently unavailable host.
                    link = try LiveLink.openLegacy(deviceName: deviceName)
                case .additional:
                    link = try LiveLink.openAdditional(slot, deviceName: deviceName)
                }
                guard link.slot == slot, link.onChange == nil else { throw LinkSlotFactory.Failure.inconsistentSlot }
                link.backgroundFlush = BackgroundFlush(system: .application)
                link.sendsPreparing = sendsPreparing
                link.scannerConsent = scanner
                #if DEBUG
                // Only the original slot, once, on the host the router owns.
                if slot == .legacy, let code = UserDefaults.standard.string(forKey: "pairCode") {
                    link.pairForTesting(code: code)
                }
                #endif
                return Endpoint(link: link, foreground: { link.foreground() }, background: { link.background() },
                                activeOwner: { link.followPushOwner($0, in: hosts) })
            },
            association: { try LinkSlotFactory.application().association(for: $0) },
            reserve: { try LinkSlotFactory.application().reserve(for: $0) },
            enrollmentAssociation: { try LinkSlotFactory.application().association(for: $0) },
            removals: (try? LinkSlotFactory.application())?.removals,
            close: { await ($0 as? LiveLink)?.close() == true },
            forget: { try LinkSlotFactory.application().forget($0) })
    }

    /// Only the installed live router can start distribution. Hosts opened
    /// on later recovery receive the same ownership callbacks.
    @MainActor
    func connectPushService() {
        Self.installation.connectPushService(self)
    }

    @MainActor
    func startAppEnrollment() {
        Self.installation.startAppEnrollment(self, using: AutomaticEnrollment.timer)
    }

    /// Call once at app start, after installing the router. Creating the
    /// singleton and connecting notifications are independent of this.
    /// Only the first start can opt in to enrollment of unkeyed assistants.
    @MainActor
    func startAutomaticEnrollment(firstKeys: Bool = false) {
        Self.installation.startAutomaticEnrollment(self, firstKeys: firstKeys, using: AutomaticEnrollment.timer)
    }
}

extension LiveLink: EnrollmentPeer {
    @MainActor var enrollmentLive: Bool {
        guard let front = enrollmentFront, let scope = front.scope else { return false }
        let state = front.snapshot
        return stateKnown && state.phase == .paired && state.reconciled && state.relaysUp > 0 &&
            state.device == scope.device && state.assistant == scope.assistant && !state.mustErase &&
            !state.unsettledDeletions.contains(scope.assistant)
    }

    @MainActor var enrollmentVacant: Bool {
        guard let state = enrollmentFront?.snapshot else { return false }
        return stateKnown && state.phase == .unpaired && !state.mustErase &&
            state.unsettledDeletions.isEmpty && state.removedWhilePairing == nil
    }

    @MainActor var pendingEnrollmentDevice: String? {
        guard let state = enrollmentFront?.snapshot, !state.indeterminate,
              state.phase == .pairing, state.assistant == slot.assistant?.hex else { return nil }
        return state.device
    }

    @MainActor func withdrawEnrollment(device: String) {
        guard pendingEnrollmentDevice == device else { return }
        // Unlike forget, giveUp can never end an established pairing.
        enrollmentFront?.onHost { host in await host.giveUp(device: device) }
    }

    @MainActor
    func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                  to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        guard let front = enrollmentFront, let receiver = destination as? LiveLink,
              receiver.slot.assistant == target.key, let extra = receiver.enrollmentFront,
              enrollmentLive, receiver.enrollmentVacant else { return false }
        return await front.enrollAssistant(target, using: access, into: extra, intent: intent)
    }
}

private extension LinkSlotFactory {
    /// reserve checks the current legacy document. It cannot tell whether
    /// a *former* pairing owns rows in that database. Reconcile both before
    /// reserving, even when the visible list is empty. No effects are run.
    func association(for key: LinkPublicKey) throws -> LinkSlot? {
        let legacy = try openLegacy()
        guard legacy.catalogAvailable,
              case .value(let known) = legacy.chat.known(),
              case .value(let rows) = legacy.chat.rows(of: key.hex),
              case .value(let deleting) = legacy.chat.owed(), !deleting.contains(key.hex),
              case .value(let purges) = legacy.chat.purges(), !purges.contains(where: { $0.assistant == key.hex })
        else { throw Failure.unavailable }

        var original = PhoneLink(device: key, storage: legacy.storage)
        original.start()
        guard original.currentPhase != .paused, !original.chatsToErase.contains(key) else {
            throw Failure.unavailable
        }
        let archived = known.contains { $0.assistant == key.hex }
        let registered = try slots().contains(.additional(key))
        if archived || original.assistant == key {
            // An unanswered request survives in the document as unpaired
            // with a key, even though no chat row appears in the UI.
            guard !registered, archived || rows.isEmpty, case .bytes = legacy.storage.load(.app),
                  original.currentPhase == .unpaired, original.unanswered == 0,
                  original.assistant == nil || original.assistant == key else { throw Failure.inconsistentSlot }
            _ = try legacy.ledger.records()
            return .legacy
        }
        guard rows.isEmpty else { throw Failure.inconsistentSlot }
        guard registered else { return nil }
        // A running front can lag a storage failure or a new pairing.
        // Revalidate the bound store before rotating a key.
        let stores = try open(.additional(key))
        var existing = PhoneLink(device: key, storage: stores.storage)
        existing.start()
        guard existing.currentPhase == .unpaired, !existing.mustErase, existing.unanswered == 0,
              case .value(let owed) = stores.chat.owed(), owed.isEmpty,
              case .value(let savedPurges) = stores.chat.purges(), savedPurges.isEmpty,
              case .value(let history) = stores.chat.rows(of: key.hex),
              case .value(let chats) = stores.chat.known(),
              history.isEmpty || chats.contains(where: { $0.assistant == key.hex }) else {
            throw Failure.inconsistentSlot
        }
        return .additional(key)
    }
}
