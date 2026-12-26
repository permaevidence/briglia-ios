import BrigliaLink
import Foundation
import Observation

/// "Remove this computer" on the settings page: the question, the choice
/// and what came of it. Closing the page before the confirmation changes
/// nothing. After it, the removal goes on by itself (`ComputerRemovals`).
@MainActor @Observable
final class ComputerDisconnectControls {
    private(set) var model: ComputerDisconnectModel?
    private(set) var unavailable: ChatPresentation.DisconnectAction?

    func open(_ displayed: ChatPresentation.DisconnectAction, from page: ChatPresentation.Page,
              presenter: ChatPresentation, in store: AppStore, editable: Bool) {
        guard editable, model == nil,
              presenter.computerDisconnectAction(from: page, in: store) == displayed else { return }
        model = store.scannerRouter.flatMap { ComputerDisconnectModel(displayed, router: $0) }
        unavailable = model == nil ? displayed : nil
    }

    func choose(_ disposition: ComputerDisconnectModel.Disposition, on displayed: ComputerDisconnectModel, editable: Bool) {
        guard model === displayed, displayed.state == .choosing else { return }
        guard editable else { close(); return }
        displayed.choose(disposition)
    }

    func confirm(_ button: ComputerDisconnectModel.Confirmation, on displayed: ComputerDisconnectModel,
                 editable: Bool) async {
        guard model === displayed, displayed.state == .confirming(button) else { return }
        guard editable else { close(); return }
        await displayed.confirm(button)
    }

    func dismiss(_ displayed: ComputerDisconnectModel, at step: ComputerDisconnectModel.State) {
        guard model === displayed, displayed.state == step else { return }
        close()
    }

    func close() {
        model = nil
        unavailable = nil
    }
}

@MainActor @Observable
final class ComputerDisconnectModel: Identifiable {
    enum Disposition { case keep, erase }

    /// One displayed question. A tap on an older one confirms nothing.
    struct Confirmation: Equatable {
        fileprivate let version = UUID()
        let computerLabel: String
        let disposition: Disposition
    }

    /// Whether the computer hears of it now. The iPhone tells it once. That
    /// message waits a week for a computer that is off, but it is lost when
    /// the iPhone itself is offline.
    enum Contact: Equatable {
        case reached, computerAway, phoneOffline

        init(_ main: AssistantState?, relays: [Relay]) {
            guard main?.isOffline == true else { self = .reached; return }
            self = relays.contains(where: \.online) ? .computerAway : .phoneOffline
        }
    }

    enum State: Equatable {
        case choosing
        case confirming(Confirmation)
        case executing
        case kept, erased, refused, unconfirmed
    }

    let id = UUID()
    let computerLabel: String
    let chatCount: Int
    private(set) var state = State.choosing
    private let computer: LinkPublicKey
    @ObservationIgnored private weak var router: AssistantLinkRouter?

    fileprivate init?(_ action: ChatPresentation.DisconnectAction, router: AssistantLinkRouter) {
        let members = router.members(of: action.computer)
        guard !members.isEmpty else { return nil }
        computer = action.computer
        computerLabel = action.computerLabel
        chatCount = members.count
        self.router = router
    }

    func contact(in store: AppStore) -> Contact {
        let main = store.assistants.first { $0.id == computer.hex }
        return Contact(main?.state, relays: main.flatMap { router?.relays(for: $0.id) } ?? [])
    }

    fileprivate func choose(_ disposition: Disposition) {
        state = .confirming(Confirmation(computerLabel: computerLabel, disposition: disposition))
    }

    fileprivate func confirm(_ displayed: Confirmation) async {
        guard state == .confirming(displayed), let router else { return }
        state = .executing
        switch await router.removals.start(computer, erase: displayed.disposition == .erase, in: router) {
        case .refused: state = .refused
        case .unfinished: state = .unconfirmed
        case .removed: state = displayed.disposition == .erase ? .erased : .kept
        }
    }
}
