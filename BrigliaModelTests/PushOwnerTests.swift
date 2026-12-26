import BrigliaLink
import XCTest

/// Only owner identities cross these endpoints. No application, push
/// service or persistent store is involved.
final class PushOwnerTests: XCTestCase {
    @MainActor
    func testObservationIsExplicitAndFollowsRecoveryOfflineAndRemoval() async throws {
        let legacy = try OwnerLink(1)
        let second = try OwnerLink(2)
        let third = try OwnerLink(3)
        var catalog: [LinkSlot] = [.legacy, .additional(second.key)]
        var failed = true
        var readable = true
        legacy.stateKnown = false
        let router = AssistantLinkRouter(factory: .init(slots: {
            guard readable else { throw LinkSlotFactory.Failure.invalidCatalog }
            return catalog
        }, open: { slot in
            if slot == .legacy { return legacy.endpoint }
            if slot == .additional(second.key) { return second.endpoint }
            guard !failed else { throw LinkSlotFactory.Failure.unavailable }
            return third.endpoint
        }, association: { _ in nil }, reserve: { .additional($0) }))
        XCTAssertEqual(legacy.reports, 0)
        XCTAssertEqual(second.reports, 0)
        router.observeActiveOwners()
        router.observeActiveOwners()
        XCTAssertEqual(second.reports, 1)
        XCTAssertNil(second.owner)
        legacy.stateKnown = true
        legacy.onChange?()
        let original = try XCTUnwrap(legacy.owner)
        XCTAssertEqual(original, router.capture(legacy.key.hex))
        XCTAssertEqual(second.owner?.assistant, second.key.hex)
        catalog.append(.additional(third.key))
        router.recover()
        XCTAssertEqual(third.reports, 0)
        XCTAssertEqual(legacy.owner, original)
        XCTAssertEqual(second.owner?.assistant, second.key.hex)
        failed = false
        router.foreground()
        XCTAssertEqual(third.owner?.assistant, third.key.hex)
        readable = false
        router.recover()
        XCTAssertNil(legacy.owner)
        XCTAssertNil(second.owner)
        XCTAssertNil(third.owner)
        readable = true
        router.recover()
        XCTAssertEqual(legacy.owner, original)
        second.stateKnown = false
        second.onChange?()
        XCTAssertNil(second.owner)
        XCTAssertEqual(legacy.owner, original)
        second.stateKnown = true
        second.device = "replacement"
        second.onChange?()
        XCTAssertEqual(second.owner?.pairing, "replacement")
        router.forget(assistantID: second.key.hex, pairing: "replacement")
        XCTAssertNil(second.owner)
        XCTAssertEqual(legacy.owner, original)
        XCTAssertEqual(third.owner?.assistant, third.key.hex)
    }

    /// The first place can't be opened at all: the others don't wait for it.
    @MainActor
    func testUnreadableFirstPlaceDoesNotSilenceTheOthers() async throws {
        let second = try OwnerLink(2)
        let router = AssistantLinkRouter(factory: .init(slots: { [.legacy, .additional(second.key)] }, open: { slot in
            guard slot != .legacy else { throw LinkSlotFactory.Failure.unavailable }
            return second.endpoint
        }, association: { _ in nil }, reserve: { .additional($0) }))
        router.observeActiveOwners()
        XCTAssertEqual(second.owner?.assistant, second.key.hex)
    }

    @MainActor
    func testArchiveConflictAndWrongSlotWithdrawOnlyAffectedOwners() async throws {
        let legacy = try OwnerLink(1)
        let other = try OwnerLink(2)
        let router = AssistantLinkRouter(factory: .init(
            slots: { [.legacy, .additional(other.key)] },
            open: { $0 == .legacy ? legacy.endpoint : other.endpoint },
            association: { _ in nil }, reserve: { .additional($0) }))
        router.observeActiveOwners()
        let current = try XCTUnwrap(other.owner)
        legacy.archive = other.key
        legacy.onChange?()
        XCTAssertNil(other.owner)
        XCTAssertEqual(legacy.owner?.assistant, legacy.key.hex)
        legacy.stateKnown = false
        legacy.onChange?()
        XCTAssertNil(legacy.owner)
        XCTAssertNil(other.owner)
        legacy.archive = nil
        legacy.stateKnown = true
        legacy.onChange?()
        XCTAssertEqual(other.owner, current)
        other.claim = legacy.key
        other.onChange?()
        XCTAssertNil(other.owner)
        XCTAssertNil(legacy.owner)
        other.claim = other.key
        other.onChange?()
        XCTAssertEqual(other.owner, current)
        XCTAssertEqual(legacy.owner?.assistant, legacy.key.hex)
    }
}

private final class OwnerLink: AssistantLink {
    let key: LinkPublicKey
    var claim: LinkPublicKey
    var archive: LinkPublicKey?
    var device: String? = "phone"
    var stateKnown = true
    var onChange: (() -> Void)?
    var owner: AssistantLinkRouter.Target?
    var reports = 0

    init(_ n: UInt8) throws {
        key = try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [n]).publicKey
        claim = key
    }

    var endpoint: AssistantLinkRouter.Endpoint {
        .init(link: self, activeOwner: { [weak self] owner in
            self?.reports += 1
            self?.owner = owner
        })
    }

    var assistants: [Assistant] {
        func row(_ key: LinkPublicKey, _ state: AssistantState) -> Assistant {
            Assistant(id: key.hex, name: "Same", computer: "Computer", version: "", state: state,
                      unread: 0, preview: "", accent: .sage)
        }
        var rows = [row(claim, device == nil ? .disconnected : .offline(since: .distantPast))]
        if let archive { rows.append(row(archive, .disconnected)) }
        return rows
    }

    func pairingID(for id: String) -> String? { id == claim.hex ? device : nil }
    func chatID(for id: String) -> String? { pairingID(for: id).map { id + $0 } }
    func composerGeneration(for id: String) -> Int { 0 }
    func forget(assistantID: String, pairing: String?) { device = nil; onChange?() }
    var pairing: PairingWait?
    var pairingRemoved: String?
    var notice: String?
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { XCTFail() }
    func cancelPairing() {}
    func dismissPairingRemoved() {}
    func dismissNotice() {}
    func deleteChat(assistantID: String) {}
    func messages(for id: String) -> [ChatMessage] { [] }
    func markRead(assistantID: String) {}
    func composer(for id: String) -> ComposerState { ComposerState() }
    func compose(_ text: String, for id: String) {}
    func record(_ on: Bool, for id: String) {}
    func setFullQuality(_ on: Bool, for id: String) {}
    func attach(_ file: PickedFile, for id: String) {}
    func detach(_ fileID: UUID, for id: String) {}
    func sendComposed(to id: String, compressTooLarge: Bool) {}
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {}
    func send(_ draft: Draft, to id: String) {}
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {}
    func retry(_ messageID: UUID, assistantID: String) {}
    func stop(assistantID: String) {}
    func perform(_ action: AssistantAction, assistantID: String) {}
    func update(_ settings: AssistantSettings, assistantID: String) {}
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func removeProvider(_ providerID: String, assistantID: String) {}
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func rename(assistantID: String, to name: String) {}
    func remote(for id: String) -> RemoteView? { nil }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
}
