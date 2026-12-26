import BrigliaLink
import Foundation
import Observation

/// Capture when rendering the settings entry. The presenter passes this same
/// value back at the tap, even if opening the sheet takes another turn.
/// The computer's first assistant carries every change out, over its own
/// connection. The chat that is open, and whether the assistant to change has
/// a chat on this phone at all, makes no difference.
struct AssistantSettingsScope: Equatable {
    /// An assistant as its computer's list names it.
    struct Member: Equatable {
        let computer: String
        let id: String
        let generation: String
    }

    let origin: ChatOrigin
    let main: AssistantTarget
    let access: AssistantDesk.Access
    let directory: ComputerDirectory
    let entry: ComputerDirectory.Entry
    let computerLabel: String

    /// What the assistants are doing just now makes no difference. Display
    /// strings that are only canonically equivalent do.
    static func == (left: Self, right: Self) -> Bool {
        left.origin == right.origin && left.main == right.main && left.access == right.access &&
            left.member == right.member && left.directory.sameList(as: right.directory) &&
            left.computerLabel.utf8.elementsEqual(right.computerLabel.utf8)
    }

    var member: Member { .init(computer: main.assistant, id: entry.identity.id, generation: entry.identity.generation) }

    /// `member` nil: the assistant whose chat is open.
    @MainActor
    init?(_ member: Member? = nil, from origin: ChatOrigin, in store: AppStore) {
        guard let member = member ?? store.assistantPanel.current?.member, origin.current(in: store), !store.isRecording, store.voiceOrigin == nil,
              store.scannerRouter != nil,
              let section = store.assistantPanel.sections.first(where: { $0.id == .computer(member.computer) }),
              !section.unreachable, section.rows.contains(where: { $0.member == member }),
              let main = section.rows.first?.target, main.assistant == member.computer,
              let report = store.aiReport(for: main), let access = report.access,
              let directory = report.directory, directory.computer.hex == main.assistant,
              (report.receipt?.revision ?? 0) <= directory.revision,
              (report.enrollmentResult?.revision ?? 0) <= directory.revision,
              !report.revoked,
              let primary = directory.entries.first, primary.identity.isMain, primary.identity.key == directory.computer,
              primary.state == .free || primary.state == .working,
              let entry = directory.entries.first(where: {
                  $0.identity.id == member.id && $0.identity.generation == member.generation
              }) else { return nil }
        if let basis = report.picker?.context {
            guard basis.computer == directory.computer, basis.target == primary.identity else { return nil }
        }
        self.origin = origin
        self.main = main
        self.access = access
        self.directory = directory
        self.entry = entry
        computerLabel = section.name
    }

    /// The same assistant through the same pairing. It can have been switched
    /// on or off in between, or have started for the first time.
    func sameAssistant(as other: Self) -> Bool {
        main == other.main && access.owner == other.access.owner && member == other.member
    }

    /// False once the computer, the pairing or the assistant is known to be
    /// another one. No answer just now says nothing of the kind.
    @MainActor
    func mayReturn(in store: AppStore) -> Bool {
        guard origin.current(in: store), store.captureChat(main.assistant) == main else { return false }
        guard let report = store.aiReport(for: main) else { return true }
        guard report.access?.owner == access.owner else { return false }
        guard let latest = report.directory else { return true }
        return latest.computer == directory.computer && latest.entries.contains {
            $0.identity.id == member.id && $0.identity.generation == member.generation
        }
    }

    @MainActor
    func current(in store: AppStore) -> AssistantDesk.Report? {
        guard Self(member, from: origin, in: store) == self, let report = store.aiReport(for: main),
              report.access == access else { return nil }
        return report
    }

    /// Taking a numbered reply rotates Access and clears discovery. A new
    /// reading of the same pairing can settle a write, never approve one.
    @MainActor
    func result(for operation: AssistantOperation, in store: AppStore) -> AssistantOperationResult? {
        guard origin.current(in: store), store.captureChat(main.assistant) == main,
              let primary = store.assistants.first(where: { $0.chatTarget == main }),
              !primary.state.isOffline, primary.state != .connecting,
              let report = store.aiReport(for: main), report.access?.owner == access.owner,
              report.pending == nil, let result = report.receipt, result.matches(operation),
              operation.target == entry.identity, operation.matches(directory) else { return nil }
        if let basis = report.picker?.context {
            guard basis.computer == directory.computer, basis.target == directory.entries.first?.identity else { return nil }
        }
        if let latest = report.directory {
            guard latest.computer == directory.computer,
                  latest.entries.first?.identity == directory.entries.first?.identity,
                  latest.revision >= directory.revision else { return nil }
            if latest.revision == directory.revision {
                guard latest.sameList(as: directory) else { return nil }
            } else if result.code == .applied, let made = result.revision {
                guard latest.revision >= made else { return nil }
                // The answer to a change that was asked about again can be
                // older than the list, which may have changed since.
                if latest.revision > made { return result }
                // Assistants that never started have no key to compare.
                let row = latest.entries.first {
                    $0.identity.id == entry.identity.id || (entry.identity.key != nil && $0.identity.key == entry.identity.key)
                }
                switch operation.action {
                case .delete: guard row == nil else { return nil }
                case .edit(let name, let character):
                    guard let row, row.identity == entry.identity, row.character == (character ?? entry.character),
                          row.name.utf8.elementsEqual((name ?? entry.name).utf8) else { return nil }
                default: return nil
                }
            }
        }
        return result
    }

    enum Finding { case waiting, done, unchanged, unknown }

    /// The computer refused a change for the old number of its list. It says
    /// the same when it had made that change and can't match it any more. So
    /// the page goes by the list that was answered after that refusal.
    @MainActor
    func finding(on operation: AssistantOperation, in store: AppStore) -> Finding {
        guard let report = store.aiReport(for: main) else { return .unknown }
        if report.refreshing || report.unanswered { return .waiting }
        guard let latest = report.directory, let asked = operation.revision, latest.revision > asked else { return .unknown }
        let row = latest.entries.first {
            $0.identity.id == entry.identity.id && $0.identity.generation == entry.identity.generation
        }
        switch operation.action {
        case .delete:
            return row == nil ? .done : .unchanged
        case .edit(let name, let character):
            guard let row else { return .unknown }
            func has(_ name: String?, _ character: AssistantCharacter?) -> Bool {
                (name.map { $0.utf8.elementsEqual(row.name.utf8) } ?? true) && (character.map { $0 == row.character } ?? true)
            }
            if has(name, character) { return .done }
            return has(name.map { _ in entry.name }, character.map { _ in entry.character }) ? .unchanged : .unknown
        default:
            return .unknown
        }
    }
}

extension AssistantPanel.Row {
    /// Nil for a chat that no computer's list goes with.
    var member: AssistantSettingsScope.Member? {
        guard case .member(let computer, let profile, let generation, _) = id else { return nil }
        return .init(computer: computer, id: profile, generation: generation)
    }
}

/// One reservation bridges the gap before the host publishes its journal.
/// Only the desk persists operations. No authentication is stored here.
@MainActor @Observable
final class AssistantSettingsRequest {
    let scope: AssistantSettingsScope
    let operation: AssistantOperation
    var sending = false
    var refused = false
    /// The reading it was sent on for the first time.
    var asked: AssistantDesk.Access?
    /// The newest change until then.
    var before: String?

    init(scope: AssistantSettingsScope, operation: AssistantOperation) {
        self.scope = scope
        self.operation = operation
    }

    func unsent(in report: AssistantDesk.Report) -> Bool {
        guard refused, !sending, let asked else { return false }
        return report.neverTook(operation, on: asked)
    }

    func matches(_ pending: AssistantOperation?) -> Bool {
        guard let pending else { return false }
        return pending.json.encoded().utf8.elementsEqual(operation.json.encoded().utf8)
    }

    func belongs(to current: AssistantSettingsScope) -> Bool {
        scope.sameAssistant(as: current) &&
        operation.target == current.entry.identity &&
        scope.entry.character == current.entry.character &&
        scope.entry.name.utf8.elementsEqual(current.entry.name.utf8) &&
        scope.directory.entries.first?.identity == current.directory.entries.first?.identity &&
        operation.matches(current.directory)
    }
}

/// Retain alongside the settings presenter. Reopening cancels the previous
/// gesture. Recovery can only adopt a journal entry for this exact row.
@MainActor
final class AssistantSettingsFlow {
    let store: AppStore
    let makeCheck: @MainActor () -> any AssistantOwnerCheck
    private weak var presented: AssistantSettingsModel?
    private var held: [String: AssistantSettingsRequest] = [:]

    init(store: AppStore, makeCheck: @escaping @MainActor () -> any AssistantOwnerCheck) {
        self.store = store
        self.makeCheck = makeCheck
    }

    func prepare(_ scope: AssistantSettingsScope) -> AssistantSettingsModel? {
        guard let report = scope.current(in: store) else { return nil }
        presented?.close()
        let computer = scope.main.assistant
        var reservation = held[computer]
        if let old = reservation, !old.sending {
            // Do not adopt a known operation ID under another pairing or
            // wipe generation, even if it reappears with different fields.
            let sameOwner = old.scope.access.owner == scope.access.owner
            let settled = report.pending == nil && report.receipt?.matches(old.operation) == true || old.unsent(in: report) ||
                report.gaveUp(old.operation, after: old.before)
            if sameOwner ? settled : report.pending?.operationID != old.operation.operationID {
                held[computer] = nil
                reservation = nil
            }
        }
        if reservation == nil, let pending = report.pending, report.receipt == nil,
           pending.target == scope.entry.identity, pending.matches(scope.directory),
           pending.action.kind == .edit || pending.action.kind == .delete {
            reservation = AssistantSettingsRequest(scope: scope, operation: pending)
            held[computer] = reservation
        }
        // One that a newer list has overtaken only blocks this page for as
        // long as the computer owes its answer.
        if let old = reservation, !old.sending, !old.belongs(to: scope), old.matches(report.pending) { reservation = nil }
        let model = AssistantSettingsModel(scope: scope, flow: self, request: reservation)
        presented = model
        return model
    }

    func reserve(_ request: AssistantSettingsRequest) {
        held[request.scope.main.assistant] = request
    }

    func release(_ request: AssistantSettingsRequest) {
        if held[request.scope.main.assistant] === request { held[request.scope.main.assistant] = nil }
    }
}
