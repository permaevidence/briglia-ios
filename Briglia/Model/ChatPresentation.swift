import BrigliaLink
import Foundation
import Observation

/// Main-actor ownership of the chat's sheet and its one possible successor.
/// The screen retains this object. Neither the store nor the router retains it.
@MainActor @Observable
final class ChatPresentation {
    struct Page: Identifiable {
        enum Content {
            case status, settings(String?), scanner(UUID)
            case ai(AIChoiceContext, AIChoiceRequest?, AssistantPanel.Row)
            case provider(AIChatAnchor, AIChoiceContext?)
            case creation(DrawerCreation, NewAssistantModel)
            /// The settings page of one assistant, straight from the list.
            case assistant(AssistantSettingsModel)
        }

        let id = UUID()
        let origin: ChatOrigin
        let content: Content
        weak var source: AppStore?

        var hostsSettings: Bool {
            switch content {
            case .settings, .provider, .assistant: return true
            default: return false
            }
        }

        func valid(in store: AppStore) -> Bool {
            guard source === store else { return false }
            switch content {
            case .scanner:
                // Connect starts its own selection intent. Once presented,
                // PairingScanner owns that intent and the new pairing ticket.
                guard store.lastChatSelection == origin.lastChatSelection else { return false }
                if let original = origin.chat, original.pairing == nil,
                   store.scannerConsent?.active?.review?.assistant == original.assistant,
                   store.target?.assistant == original.assistant { return true }
                let now = ChatOrigin(store)
                return origin.chat == now.chat && origin.owner == now.owner
            case .status:
                return origin.current(in: store) && store.current?.state.isDisconnected == false
            case .settings:
                // The sample's settings list supports switching examples in place.
                if !store.isLive { return store.assistants.contains { $0.chatTarget == origin.chat } }
                // Plain unpair can keep this assistant's read-only chat.
                // The old Add callback still requires the exact origin.
                if store.current?.state.isDisconnected == true, store.currentID == origin.chat?.assistant,
                   store.selection == origin.selection { return true }
                return origin.current(in: store)
            case .ai(let context, _, _):
                return origin.current(in: store) && store.voiceOrigin == nil &&
                    (context.reading(in: store) != nil || context.waiting(in: store))
            case .provider(let anchor, let context):
                guard origin.current(in: store), store.voiceOrigin == nil, anchor.visible(in: store) else { return false }
                guard let context else { return true }
                guard context.source == anchor.chat else { return false }
                guard let report = store.aiReport(for: anchor.chat) else { return true }
                guard report.access?.owner == context.access.owner else { return false }
                if let directory = report.directory {
                    guard directory.computer == context.snapshot.context.computer,
                          directory.entries.first?.identity == context.snapshot.context.target else { return false }
                }
                if let basis = report.picker?.context {
                    return basis.computer == context.snapshot.context.computer && basis.target == context.snapshot.context.target
                }
                return true
            case .creation(let action, _):
                return origin.current(in: store) && store.voiceOrigin == nil && !store.isRecording &&
                    action.ownsMain(in: store)
            case .assistant:
                return origin.current(in: store) && store.voiceOrigin == nil && !store.isRecording
            }
        }
    }

    private struct Handoff {
        let action: DrawerCreation
        let result: CreatedAssistant
    }

    private struct Reservation {
        let action: DrawerCreation
        let model: NewAssistantModel
        let pending: AssistantOperation?
    }

    private(set) var page: Page?
    private var successor: Page?
    private var closingForm: Page?
    private var waiting: Handoff?
    private var flow: NewAssistantFlow?
    private var dismissed: [String: Reservation] = [:]
    private var settingsFlow: AssistantSettingsFlow?
    private(set) var editor: AssistantSettingsModel?
    private var closingEditor: UUID?
    private var settingsVisit = UUID()
    private var settingsRoot = false
    private var active = true

    var awaitingChat: String? { closingForm == nil ? waiting?.result.operationID : nil }
    var hasHandoff: Bool { waiting != nil || successor != nil }
    /// A form is open that follows the newest list of its computer.
    var hasForm: Bool {
        if case .creation? = page?.content { return true }
        return editor != nil
    }

    func interrupt() {
        successor = nil
        closingForm = nil
        waiting = nil
    }

    func visible(_ item: Page, in store: AppStore) -> Bool {
        page?.id == item.id && item.valid(in: store)
    }

    func dismiss(_ item: Page) {
        guard page?.id == item.id else { return }
        invalidateSettings(from: item)
        if case .creation(let action, let model) = item.content {
            // SwiftUI can clear the binding synchronously inside dismiss(),
            // before the form returns its accounts or receipt callback.
            closingForm = item
            model.close()
            if model.hasRequest {
                let pending = action.pending ?? model.flow.store.aiReport(for: action.source.main)?.pending
                dismissed[action.source.main.assistant] = Reservation(action: action, model: model, pending: pending)
            }
        }
        page = nil
    }

    func reconcile(in store: AppStore) {
        if let page, !page.valid(in: store) {
            dismiss(page)
            interrupt()
        }
        if case .creation(_, let model)? = page?.content { model.refresh() }
        if let page, let editor {
            if ownsEditor(editor, from: page, in: store) {
                editor.reconcile()
            } else {
                invalidateSettings(from: page)
            }
        }
        releaseOtherStore(in: store)
        if let successor, !successor.valid(in: store) || !successor.origin.current(in: store) {
            interrupt()
        }
        if let action = waiting?.action, !action.origin.current(in: store) || !action.ownsMain(in: store) ||
            store.isRecording || store.voiceOrigin != nil {
            interrupt()
        }
    }

    func open(_ content: Page.Content, from origin: ChatOrigin, in store: AppStore) {
        guard page == nil, origin.current(in: store) else { return }
        let item = Page(origin: origin, content: content, source: store)
        guard item.valid(in: store) else { return }
        switch content {
        case .scanner: guard store.canOpenScanner else { return }
        case .ai(let context, _, let row):
            guard row.target == origin.chat, context.source == origin.chat,
                  context.creationRevision == nil, context.current(in: store) != nil else { return }
        case .provider(_, let context):
            guard context == nil, let entry = AIChoiceEntry(store: store), entry.context == nil else { return }
        default: break
        }
        interrupt()
        releaseOtherStore(in: store)
        present(item)
    }

    private func present(_ item: Page) {
        // A Provider shortcut also uses SettingsScreen. It cannot offer
        // management until the user actually returns to the root.
        switch item.content {
        case .settings(nil), .assistant: settingsRoot = true
        default: settingsRoot = false
        }
        page = item
    }

    func drawerAction(_ section: AssistantPanel.Section, in store: AppStore) -> DrawerCreation? {
        var previous: NewAssistantModel?
        if case .computer(let key) = section.id, let held = dismissed[key],
           held.model.flow.store === store, let main = section.rows.first?.target,
           let report = store.aiReport(for: main) {
            if let pending = report.pending, let original = held.pending {
                if report.access?.owner == held.action.access.owner {
                    guard original.json.encoded().utf8.elementsEqual(pending.json.encoded().utf8) else { return nil }
                } else if original.operationID == pending.operationID {
                    return nil
                }
            }
            if held.action.ownsMain(in: store) {
                switch held.model.state {
                case .waiting, .created: previous = held.model
                case .unconfirmed where report.pending != nil: previous = held.model
                default: break
                }
            }
        }
        return DrawerCreation(section, store: store, previous: previous)
    }

    @discardableResult
    func create(_ action: DrawerCreation, panel: AssistantPanel, in store: AppStore) -> Bool {
        guard page == nil, let router = store.scannerRouter,
              let section = panel.sections.first(where: { $0.id == .computer(action.source.main.assistant) }),
              drawerAction(section, in: store) == action else { return false }
        let flow = self.flow ?? NewAssistantFlow(store: store, link: router)
        guard flow.store === store, flow.link === router else { return false }
        self.flow = flow
        let model: NewAssistantModel
        if action.recovering {
            guard let resumed = flow.resumePending(on: action.source.main), resumed.hasRequest,
                  resumed.source == action.source else {
                dismissed[action.source.main.assistant] = nil
                return false
            }
            if let retry = resumed.button {
                guard retry.retry, let pending = action.pending,
                      pending.json.encoded().utf8.elementsEqual(retry.operation.json.encoded().utf8) else {
                    resumed.close()
                    return false
                }
            }
            model = resumed
        } else {
            guard panel.permits(action.source) else { return false }
            model = flow.prepare(action.source)
            guard !model.hasRequest else { model.close(); return false }
        }
        dismissed[action.source.main.assistant] = nil
        open(.creation(action, model), from: action.origin, in: store)
        return page != nil
    }

    func settings(_ name: String, from item: Page, in store: AppStore) {
        guard visible(item, in: store), case .status = item.content else { return }
        dismiss(item)
        successor = Page(origin: item.origin, content: .settings(name), source: store)
    }

    func scan(from item: Page, in store: AppStore) {
        guard editor == nil, closingEditor == nil, visible(item, in: store),
              item.origin.current(in: store), store.canOpenScanner else { return }
        switch item.content {
        case .provider, .settings:
            dismiss(item)
            successor = Page(origin: item.origin, content: .scanner(UUID()), source: store)
        default: break
        }
    }

    func scanning(_ session: UUID, in store: AppStore) -> Bool {
        guard let page, case .scanner(let current) = page.content else { return false }
        return current == session && page.valid(in: store)
    }

    private func ownsForm(_ item: Page) -> Bool {
        page?.id == item.id || (page == nil && closingForm?.id == item.id)
    }

    /// The gesture itself is the only point that may switch chats. The
    /// dismissal completion can present the captured page or discard it.
    func accounts(_ displayed: AIChoiceContext, from item: Page, in store: AppStore) {
        guard item.valid(in: store) else { return }
        let context: AIChoiceContext
        switch item.content {
        case .ai(let original, _, _):
            // Review current choices can refresh the draft inside the same
            // sheet. Only a fresh reading of that very same identity counts.
            guard visible(item, in: store), displayed == original, original.source == item.origin.chat,
                  let anchor = AIChatAnchor(store), let current = AIChoiceContext.chat(anchor, in: store),
                  current.access.owner == original.access.owner,
                  current.snapshot.context.computer == original.snapshot.context.computer,
                  current.snapshot.context.target == original.snapshot.context.target else { return }
            context = current
        case .creation(let action, let model):
            context = displayed
            guard ownsForm(item), !action.recovering, !model.hasRequest,
                  action.source.main == context.source, action.ownsMain(in: store),
                  context.creationRevision.map({ String($0) }) == model.source.revision,
                  context.current(in: store)?.pending == nil else { return }
        default: return
        }
        guard let report = context.current(in: store) else { return }
        dismiss(item)
        interrupt()
        if store.target != context.source {
            guard store.selectChat(context.source, ifUnchanged: item.origin.selection) else { return }
        }
        guard let anchor = AIChatAnchor(store), anchor.chat == context.source,
              store.aiReport(for: anchor.chat) == report else { return }
        successor = Page(origin: ChatOrigin(store), content: .provider(anchor, context), source: store)
    }

    func created(_ result: CreatedAssistant, from item: Page, in store: AppStore, allowNavigation: Bool = true) {
        guard ownsForm(item), case .creation(let action, let model) = item.content,
              item.valid(in: store), model.state == .created,
              let receipt = store.aiReport(for: action.source.main)?.receipt,
              receipt.code == .applied, receipt.kind == .create, receipt.computer == result.computer,
              receipt.operationID == result.operationID, receipt.target == result.identity,
              receipt.revision == result.revision else { return }
        dismiss(item)
        dismissed[action.source.main.assistant] = nil
        // A recovery gesture reviews a write. It never renews an old
        // invitation to navigate, even when the user returned to that chat.
        if allowNavigation && !action.recovering { waiting = Handoff(action: action, result: result) }
    }

    func didDismiss(in store: AppStore) {
        guard page == nil else { return }
        closingForm = nil
        guard let next = successor else { return }
        successor = nil
        guard next.origin.current(in: store), next.valid(in: store) else { return }
        if case .scanner = next.content, !store.canOpenScanner { return }
        if case .provider(let anchor, let context?) = next.content {
            guard let report = store.aiReport(for: anchor.chat), report.access == context.access,
                  report.picker == context.snapshot else { return }
            if let revision = context.creationRevision {
                guard report.directory?.revision == revision, report.directory?.canCreate == true,
                      report.pending == nil else { return }
            }
        }
        present(next)
    }

    func advance(in store: AppStore) async {
        guard !Task.isCancelled, let handoff = waiting, closingForm == nil, page == nil else { return }
        reconcile(in: store)
        guard waiting != nil else { return }
        let progress = await handoff.result.advance(enrollIfNeeded: false)
        if waiting?.result === handoff.result, progress != .waiting { waiting = nil }
    }
}

extension ChatPresentation {
    /// A new visit to the same Settings root (including returning from an
    /// editor) needs a new gesture, even if discovery hasn't changed.
    struct AssistantAction: Equatable {
        fileprivate let pageID: UUID
        fileprivate let visit: UUID
        let scope: AssistantSettingsScope
        fileprivate let pending: Data?
    }

    private func releaseOtherStore(in store: AppStore) {
        if let settingsFlow, settingsFlow.store !== store { self.settingsFlow = nil }
        if let flow, flow.store !== store {
            interrupt()
            self.flow = nil
            dismissed.removeAll()
        }
    }

    private func available(_ scope: AssistantSettingsScope, from item: Page, in store: AppStore) -> Bool {
        guard item.hostsSettings, settingsRoot, visible(item, in: store), !hasHandoff,
              item.origin == scope.origin else { return false }
        return idle(scope, in: store)
    }

    /// Only the first assistant carries the change out, so only it has to
    /// have nothing else under way.
    private func idle(_ scope: AssistantSettingsScope, in store: AppStore) -> Bool {
        guard scope.origin.current(in: store), !store.isRecording, store.voiceOrigin == nil, store.scannerConsent?.active == nil,
              store.scannerRouter?.enrollmentReady == true, store.notice == nil,
              let report = store.aiReport(for: scope.main), report.pending?.action.kind != .pick,
              report.deferred == nil, report.picker?.change?.status != .pending,
              report.lookingUp == nil else { return false }
        if let place = scope.main.place, let request = store.aiRequests[place], request.access == report.access {
            switch request.status(in: report) {
            case .pending, .sending, .unconfirmed: return false
            default: break
            }
        }
        return true
    }

    /// `member` nil: the assistant whose chat is open.
    func assistantAction(_ member: AssistantSettingsScope.Member? = nil, from item: Page, in store: AppStore) -> AssistantAction? {
        guard active, settingsRoot, editor == nil, closingEditor == nil,
              let scope = AssistantSettingsScope(member, from: item.origin, in: store),
              available(scope, from: item, in: store) else { return nil }
        let pending = store.aiReport(for: scope.main)?.pending
        return AssistantAction(pageID: item.id, visit: settingsVisit, scope: scope,
                               pending: pending.map { Data($0.json.encoded().utf8) })
    }

    /// Why the assistant can't be edited or deleted just now. Nil also while
    /// only this page still has something of its own to finish.
    func assistantObstacle(_ member: AssistantSettingsScope.Member? = nil, from item: Page, in store: AppStore) -> AssistantObstacle? {
        guard active, settingsRoot, editor == nil, closingEditor == nil, !hasHandoff, visible(item, in: store),
              assistantAction(member, from: item, in: store) == nil else { return nil }
        return AssistantObstacle(editing: member, in: store)
    }

    /// "Remove this computer", for the computer of the chat these settings
    /// were opened from. Also offered while that computer is off. Not for a
    /// computer with one assistant: "Forget" does the same there.
    struct DisconnectAction: Equatable {
        let computer: LinkPublicKey
        /// Empty when the computer never said its name.
        let name: String
        var computerLabel: String { name.isEmpty ? L("disconnect.thisComputer") : name }
    }

    func computerDisconnectAction(from item: Page, in store: AppStore) -> DisconnectAction? {
        guard active, settingsRoot, item.hostsSettings, visible(item, in: store), editor == nil, closingEditor == nil,
              !hasHandoff, item.origin.current(in: store), let chat = item.origin.chat,
              !store.isRecording, store.voiceOrigin == nil, store.scannerConsent?.active == nil,
              let computer = store.scannerRouter?.removableComputer(of: chat.assistant) else { return nil }
        let panel = AssistantPanel(assistants: store.assistants, selected: chat, computers: store.pairedComputers)
        guard !panel.canForgetCurrent else { return nil }
        let section = panel.sections.first { $0.rows.contains(where: \.selected) }
        return DisconnectAction(computer: computer, name: section?.name ?? "")
    }

    @discardableResult
    func editAssistant(_ action: AssistantAction, from item: Page, in store: AppStore,
                       makeFlow: (AppStore) -> AssistantSettingsFlow) -> Bool {
        let member = action.scope.member
        guard assistantAction(member, from: item, in: store) == action else { return false }
        if settingsFlow == nil {
            let flow = makeFlow(store)
            guard flow.store === store, assistantAction(member, from: item, in: store) == action else { return false }
            settingsFlow = flow
        }
        guard let flow = settingsFlow, flow.store === store, let model = flow.prepare(action.scope) else { return false }
        settingsVisit = UUID()
        editor = model
        return true
    }

    /// The same page from the list beside the chat, for an assistant without
    /// a chat on this phone. The tap brings back what the list showed.
    func listedAssistant(_ member: AssistantSettingsScope.Member, from origin: ChatOrigin,
                         in store: AppStore) -> AssistantSettingsScope? {
        guard active, page == nil, let scope = AssistantSettingsScope(member, from: origin, in: store),
              idle(scope, in: store) else { return nil }
        return scope
    }

    @discardableResult
    func editAssistant(_ scope: AssistantSettingsScope, in store: AppStore,
                       makeFlow: (AppStore) -> AssistantSettingsFlow) -> Bool {
        guard listedAssistant(scope.member, from: scope.origin, in: store) == scope else { return false }
        releaseOtherStore(in: store)
        let flow = settingsFlow ?? makeFlow(store)
        guard flow.store === store, let model = flow.prepare(scope) else { return false }
        interrupt()
        settingsFlow = flow
        present(Page(origin: scope.origin, content: .assistant(model), source: store))
        editor = model
        return true
    }

    func ownsEditor(_ model: AssistantSettingsModel, from item: Page, in store: AppStore) -> Bool {
        guard editor === model, settingsFlow?.store === store else { return false }
        // What was typed outlives a lost connection. Only Save needs an answer.
        // A page that has to say how a deletion stands doesn't just close.
        if model.stays {
            return visible(item, in: store) && settingsRoot && !hasHandoff && !store.isRecording &&
                store.voiceOrigin == nil && store.scannerConsent?.active == nil && model.scope.mayReturn(in: store)
        }
        guard available(model.scope, from: item, in: store) else { return false }
        // A numbered reply rotates the reading and can clear discovery.
        // Only the model can correlate that reply with its reservation.
        return model.state != .stale
    }

    func invalidateSettings(from item: Page) {
        guard page?.id == item.id, item.hostsSettings else { return }
        settingsVisit = UUID()
        closingEditor = nil
        let old = editor
        editor = nil
        old?.close()
        // That page is only the editor.
        if case .assistant = item.content { page = nil }
    }

    func settingsNavigation(atRoot: Bool, from item: Page) {
        guard page?.id == item.id, item.hostsSettings, settingsRoot != atRoot else { return }
        settingsRoot = atRoot
        invalidateSettings(from: item)
    }

    func settingsActivity(active: Bool, background: Bool) {
        self.active = active && !background
        if background, let page, editor?.drafting != true {
            invalidateSettings(from: page)
        } else {
            editor?.activityChanged(active: active, background: false)
        }
    }

    /// The sheet calls dismiss() immediately before its applied callback.
    /// SwiftUI may clear the binding synchronously. Keep only the closing
    /// ID until disappearance, never an old model or an authentication.
    func dismissEditor(_ model: AssistantSettingsModel, from item: Page) {
        guard page?.id == item.id, editor === model else { return }
        closingEditor = model.id
        editor = nil
        model.close()
    }

    func editorDisappeared(_ model: AssistantSettingsModel, from item: Page) {
        guard page?.id == item.id else { return }
        dismissEditor(model, from: item)
        if closingEditor == model.id { closingEditor = nil }
    }

    /// AssistantSettingsSheet already took the model's one-shot completion.
    /// Recheck the live receipt even when dismiss() has closed the model.
    /// Only the editor ends here. The router owns the directory and chat.
    @discardableResult
    func applied(_ completion: AssistantSettingsModel.Completion, editor model: AssistantSettingsModel,
                 from item: Page, in store: AppStore) -> Bool {
        let scope = model.scope
        guard active, editor === model || closingEditor == model.id, settingsFlow?.store === store,
              available(scope, from: item, in: store), model.hasRequest, completion.scope == scope,
              model.state == .applied || model.state == .stale,
              completion.result.code == .applied,
              scope.result(for: completion.operation, in: store) == completion.result else { return false }
        switch completion.operation.action {
        case .edit(let name, let character):
            guard (name ?? scope.entry.name).utf8.elementsEqual(model.finalName.utf8),
                  (character ?? scope.entry.character) == model.character else { return false }
        case .delete:
            guard !model.isMain, !model.changed else { return false }
        default: return false
        }
        invalidateSettings(from: item)
        return true
    }
}
