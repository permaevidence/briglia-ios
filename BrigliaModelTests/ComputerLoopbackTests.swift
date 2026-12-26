#if DEBUG && targetEnvironment(simulator) && BRIGLIA_MODEL_TESTS
import BrigliaLink
import CryptoKit
import Darwin
import Foundation
import XCTest

private struct LoopbackOffer: CustomReflectable {
    let payload: String
    let main: LinkPublicKey
    let relay: RelayAddress
    let expires: Int64
    var customMirror: Mirror { Mirror(self, children: [:]) }

    static func admissible(_ file: stat) -> Bool {
        file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && file.st_nlink == 1 &&
            file.st_size > 0 && file.st_size <= off_t(PairingOffer.maximumPayloadBytes)
    }

    static func unchanged(_ entry: stat, _ opened: stat) -> Bool {
        admissible(entry) && admissible(opened) && entry.st_dev == opened.st_dev &&
            entry.st_ino == opened.st_ino && entry.st_size == opened.st_size &&
            entry.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec &&
            entry.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec
    }

    init?(_ bytes: [UInt8], now: Int64) {
        guard !bytes.isEmpty, bytes.count <= PairingOffer.maximumPayloadBytes,
              let text = String(bytes: bytes, encoding: .utf8),
              let offer = try? PairingOffer(payload: text),
              let canonical = try? offer.payload(), canonical.utf8.elementsEqual(bytes),
              offer.name == "First", now >= 0, offer.expiresAt > now,
              offer.expiresAt - now <= PairingOffer.lifetimeSeconds,
              offer.relays.count == 1, let address = RelayAddress(offer.relays[0]),
              (1024...65535).contains(address.port),
              offer.relays[0] == "ws://127.0.0.1:\(address.port)/" else { return nil }
        payload = text
        main = offer.assistant
        relay = address
        expires = offer.expiresAt
    }

    func matches(_ directory: ComputerDirectory?) -> Bool {
        guard let directory, directory.computer == main, directory.entries.count == 1,
              let entry = directory.entries.first else { return false }
        return entry.identity.isMain && entry.identity.key == main && entry.name == "First"
    }
}

/// One pin for the entire host lifetime, including hub replacement. Even
/// an authenticated relay-set change cannot supply a new destination.
private final class PinnedSockets: RelaySocketFactory, @unchecked Sendable {
    typealias Delivery = @Sendable (SocketEvent) -> Bool
    private let pin: RelayAddress
    private let dial: @Sendable (UInt16, @escaping Delivery) -> RelaySocket
    private let lock = NSLock()
    private var current: RelaySocket?
    private var refused = false
    private var stopped = false

    init(_ offer: LoopbackOffer, dial: @escaping @Sendable (UInt16, @escaping Delivery) -> RelaySocket) {
        pin = offer.relay
        self.dial = dial
    }

    init(work: WorkPin, dial: @escaping @Sendable (UInt16, @escaping Delivery) -> RelaySocket) {
        pin = work.relay
        self.dial = dial
    }

    func open(_ address: RelayAddress, deliver: @escaping Delivery) -> RelaySocket {
        let socket: RelaySocket? = lock.withLock {
            guard !stopped, !refused, address == pin else {
                refused = true
                current?.close()
                current = nil
                return nil
            }
            current?.close()
            let next = dial(UInt16(pin.port), deliver)
            current = next
            return next
        }
        if let socket { return socket }
        _ = deliver(.closed)
        return NullRelaySocket()
    }

    var rejected: Bool { lock.withLock { refused } }

    func shutdown() {
        lock.withLock {
            stopped = true
            current?.close()
            current = nil
        }
    }
}

/// RemoteDesk only publishes answers to outstanding state_get IDs. Require
/// a second, newer request in this exact chat after the explicit refresh.
private struct StateRead {
    let scope: ChatScope
    let previous: String
    let since: Int64

    func confirmed(by report: RemoteDesk.Report) -> Bool {
        guard report.scope == scope, let state = report.state, state.version == 1,
              state.id != previous, !state.id.isEmpty, state.status?.working != nil,
              let asked = report.stateAskedAt, asked >= since,
              let received = report.stateAt, received >= asked else { return false }
        return true
    }
}

/// Compare authenticated readings with the isolated refusal scenario. These
/// values are expectations only. The host supplies both discovery rounds.
private struct DeclineContract {
    let directory: ComputerDirectory
    let picker: PickerSnapshot

    init(main: LinkPublicKey) throws {
        let identity = try AssistantIdentity(id: "default", generation: "first", key: main)
        let row = try ComputerDirectory.Entry(identity: identity, character: .bree, name: "First", state: .working)
        directory = try ComputerDirectory(computer: main, revision: 1, name: "Desktop", reason: nil, entries: [row])
        let context = try PickerBasis(computer: main, target: identity, basis: String(repeating: "a", count: 64))
        let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
        let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
        picker = try PickerSnapshot(context: context, providers: [provider], active: provider.id)
    }

    func complete(_ report: RemoteDesk.Report) -> Bool {
        let desk = report.operations
        guard let owner = desk.access?.owner, owner.pairing > 0, owner.scope == report.scope,
              owner.scope.assistant == directory.computer.hex, !report.asking, report.records.isEmpty,
              let state = report.state, state.version == 1, !state.id.isEmpty, state.status?.working == true,
              let asked = report.stateAskedAt, let received = report.stateAt, received >= asked else { return false }
        return !desk.refreshing && desk.directory == directory && desk.picker == picker &&
            desk.hosts == nil && desk.lookingUp == nil && desk.pending == nil && !desk.retryable &&
            desk.deferred == nil && desk.enrolling == nil && desk.enrollmentResult == nil
    }

    func permits(_ operation: AssistantOperation) -> Bool {
        operation.matches(directory) && operation.target == picker.context.target &&
            operation.action == .create(name: "Work", character: .ginger, choice: nil)
    }
}

private struct DeclineRequest {
    let contract: DeclineContract
    let access: AssistantDesk.Access
    let operation: AssistantOperation
    let read: StateRead

    init?(_ contract: DeclineContract, before: RemoteDesk.Report, operation: AssistantOperation, since: Int64) {
        guard contract.complete(before), before.operations.receipt == nil, contract.permits(operation),
              let access = before.operations.access, let previous = before.state?.id,
              let received = before.stateAt, received <= since else { return nil }
        self.contract = contract
        self.access = access
        self.operation = operation
        read = StateRead(scope: access.owner.scope, previous: previous, since: since)
    }

    func accepts(_ intent: AssistantDesk.Intent, using current: AssistantDesk.Access) -> Bool {
        guard current == access, case .submit(let proposed) = intent else { return false }
        return proposed.json == operation.json
    }

    func settled(by report: RemoteDesk.Report) -> Bool {
        let desk = report.operations
        guard contract.complete(report), read.confirmed(by: report),
              desk.access != access, desk.access?.owner == access.owner,
              let receipt = desk.receipt, receipt.matches(operation) else { return false }
        return receipt.code == .nameTaken && receipt.revision == nil
    }

    /// Ordered front reports can arrive between two polling turns. The
    /// write must be pending before the receipt, then the new reading
    /// must have an outstanding state_get before its answer can count.
    struct Progress {
        private var sawPending = false
        private var refreshed: AssistantDesk.Access?
        private var asked = false

        mutating func observe(_ report: RemoteDesk.Report, for request: DeclineRequest) -> Bool {
            let desk = report.operations
            guard let access = desk.access, access.owner == request.access.owner,
                  report.scope == access.owner.scope, desk.enrolling == nil, desk.enrollmentResult == nil,
                  let id = report.state?.id else { return false }
            if let receipt = desk.receipt {
                guard sawPending, desk.pending == nil, receipt.matches(request.operation), receipt.code == .nameTaken,
                      access != request.access, refreshed == nil || refreshed == access else { return false }
                refreshed = access
                if id != request.read.previous { return asked && !report.asking }
                if report.asking { asked = true }
                return true
            }
            guard refreshed == nil, access == request.access, !report.asking, id == request.read.previous else {
                return false
            }
            guard let pending = desk.pending else { return !sawPending }
            guard pending.json == request.operation.json else { return false }
            sawPending = true
            return true
        }

        func confirms(_ request: DeclineRequest, in report: RemoteDesk.Report) -> Bool {
            asked && report.operations.access == refreshed && request.settled(by: report)
        }
    }
}

/// The test picker is presentation data. Only the authenticated directory
/// supplies the computer, main generation and revision for this write.
private struct WaitingRequest {
    let before: RemoteDesk.Report
    let access: AssistantDesk.Access
    let directory: ComputerDirectory
    let operation: AssistantOperation
    let read: StateRead

    static func picker(_ main: LinkPublicKey, _ first: AssistantIdentity) throws -> PickerSnapshot {
        let context = try PickerBasis(computer: main, target: first, basis: String(repeating: "a", count: 64))
        let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
        let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
        return try PickerSnapshot(context: context, providers: [provider], active: provider.id)
    }

    static func isolated(_ report: RemoteDesk.Report) -> Bool {
        let desk = report.operations
        return report.records.isEmpty && !report.hostPicker.open && desk.hosts == nil && desk.lookingUp == nil &&
            desk.deferred == nil && desk.enrolling == nil && desk.enrollmentResult == nil
    }

    init?(main: LinkPublicKey, before: RemoteDesk.Report, operation: AssistantOperation, since: Int64) {
        let desk = before.operations
        guard Self.isolated(before), !desk.refreshing, !desk.retryable, desk.pending == nil, desk.receipt == nil,
              let access = desk.access, access.owner.pairing > 0, access.owner.scope == before.scope,
              access.assistant == main.hex, let directory = desk.directory, directory.computer == main,
              directory.canCreate, directory.entries.count == 1, let first = directory.entries.first,
              first.identity.isMain, first.identity.key == main, first.name == "First", first.character == .bree,
              first.state == .free || first.state == .working,
              let picker = try? Self.picker(main, first.identity), desk.picker?.json == picker.json,
              !before.asking, let state = before.state, state.version == 1, !state.id.isEmpty,
              state.status?.working == (first.state == .working),
              let asked = before.stateAskedAt, let received = before.stateAt, asked <= received, received <= since,
              UUID(uuidString: operation.operationID)?.uuidString == operation.operationID,
              operation.matches(directory), operation.target == first.identity,
              operation.action == .create(name: "Work", character: .ginger, choice: nil) else { return nil }
        self.before = before
        self.access = access
        self.directory = directory
        self.operation = operation
        read = StateRead(scope: access.owner.scope, previous: state.id, since: since)
    }

    func accepts(_ intent: AssistantDesk.Intent, using current: AssistantDesk.Access, in report: RemoteDesk.Report) -> Bool {
        guard current == access, report == before, case .submit(let proposed) = intent else { return false }
        return proposed.json == operation.json
    }

    /// Check the sole outgoing item synchronously at host publication,
    /// before an ack can retire it. Never retain the document or log it.
    static func queued(_ bytes: [UInt8], operation: AssistantOperation, owner: AssistantJournal.Owner) -> Bool {
        guard let document = try? LinkJSON.parse(bytes: bytes, maximumBytes: 65_535),
              document.member("assistant")?.stringValue == owner.scope.assistant,
              document.member("pairing")?.integerValue == owner.pairing,
              document.member("gen")?.integerValue == owner.scope.wipe,
              document.member("session")?.integerValue == 1, document.member("next")?.integerValue == 2,
              let items = document.member("items")?.arrayValue, items.count == 1, let item = items.first,
              item.member("seq")?.integerValue == 1, item.member("gen")?.integerValue == owner.scope.wipe,
              item.member("kind")?.integerValue == Int64(LinkEnvelope.controlKind),
              let id = item.member("mid")?.stringValue, id.hasPrefix("ao."),
              let attempt = UUID(uuidString: String(id.dropFirst(3))), id == "ao." + attempt.uuidString,
              attempt.uuidString != operation.operationID, operation.computer.hex == owner.scope.assistant,
              let expected = try? operation.request(id: id, pairing: owner.pairing),
              let content = item.member("content")?.stringValue else { return false }
        return content.utf8.elementsEqual(expected.encoded().utf8)
    }

    func applied(_ result: AssistantOperationResult) -> Bool {
        result.matches(operation) && result.code == .applied && result.revision == directory.revision + 1 &&
            !result.target.isMain && result.target.key == nil && result.target.generation != operation.target.generation
    }

    func rediscovered(_ next: ComputerDirectory, result: AssistantOperationResult) -> Bool {
        guard applied(result), next.computer == directory.computer, next.revision == result.revision,
              next.name.utf8.elementsEqual(directory.name.utf8), next.reason == directory.reason,
              next.entries.count == 2, next.entries.first == directory.entries.first,
              let work = next.entries.last else { return false }
        return work.identity == result.target && work.name == "Work" && work.character == .ginger && work.state == .off
    }
}

/// Follow changes to the desk in publication order. An ack may clear
/// unanswered before the receipt. It cannot satisfy any of the reads.
private struct WaitingProgress {
    let request: WaitingRequest
    private(set) var last: RemoteDesk.Report

    init(_ request: WaitingRequest) {
        self.request = request
        last = request.before
    }

    mutating func observe(_ report: RemoteDesk.Report, stored: Int64, unanswered: Int) -> Bool {
        let desk = report.operations
        let old = last.operations
        guard report != last, WaitingRequest.isolated(report), report.scope == request.read.scope,
              let access = desk.access, access.owner == request.access.owner, (0...1).contains(unanswered)
        else { return false }
        if let result = desk.receipt {
            guard stored == 1, !desk.retryable, desk.pending == nil, request.applied(result),
                  access != request.access else { return false }
            if let previous = old.receipt {
                guard result == previous, access == old.access,
                      old.directory == nil || old.directory == desk.directory,
                      old.picker == nil || old.picker == desk.picker else { return false }
            } else {
                // A receipt invalidates both readings before either can return.
                guard old.pending?.json == request.operation.json, desk.refreshing,
                      desk.directory == nil, desk.picker == nil else { return false }
            }
            if let directory = desk.directory, !request.rediscovered(directory, result: result) { return false }
            if let picker = desk.picker, picker.json != request.before.operations.picker?.json { return false }
            guard desk.refreshing == (desk.directory == nil || desk.picker == nil) else { return false }

            if report.state == last.state {
                guard report.stateAt == last.stateAt, report.stateAskedAt == last.stateAskedAt,
                      !last.asking || report.asking, !report.asking || report.state?.id == request.read.previous
                else { return false }
            } else {
                guard last.asking, !report.asking, last.state?.id == request.read.previous,
                      request.read.confirmed(by: report),
                      report.state?.status?.working == request.before.state?.status?.working else { return false }
            }
        } else {
            guard stored == 0, old.receipt == nil, desk.pending?.json == request.operation.json,
                  old.pending != nil || unanswered == 1, desk.retryable == (unanswered == 0) else { return false }
            var expected = request.before
            expected.operations.pending = request.operation
            expected.operations.retryable = desk.retryable
            guard report == expected, !old.retryable else { return false }
        }
        last = report
        return true
    }

    func confirms(_ report: RemoteDesk.Report) -> Bool {
        report == last && last.operations.receipt != nil && !last.operations.refreshing &&
            !last.asking && request.read.confirmed(by: last)
    }
}

/// The first ack retires a transport item only. A second item must come
/// from an explicit retry of the held write. The ordinary settlement
/// checks apply only after we have observed that second item.
private struct RecoveryProgress {
    let request: WaitingRequest
    private var progress: WaitingProgress
    private var intents = 0
    private var attempts: [String] = []
    private var acks = 0
    private var outstanding = false
    private(set) var reply: AssistantOperationResult?
    var queuedCount: Int { attempts.count }

    init(_ request: WaitingRequest) {
        self.request = request
        progress = WaitingProgress(request)
    }

    func held(_ report: RemoteDesk.Report) -> Bool {
        intents == 1 && attempts.count == 1 && acks == 1 && !outstanding && reply == nil &&
            report == progress.last && report.operations.retryable && report.operations.receipt == nil &&
            report.operations.pending?.json == request.operation.json && report.operations.access == request.access
    }

    mutating func admit(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access,
                        in report: RemoteDesk.Report) -> Bool {
        switch intent {
        case .submit:
            guard intents == 0, request.accepts(intent, using: access, in: report) else { return false }
        case .retry(let id):
            guard held(report), access == request.access, id == request.operation.operationID else { return false }
        default: return false
        }
        intents += 1
        return true
    }

    /// The host accepts a late answer to either journaled ID. This
    /// exercise requires the answer addressed specifically to item two.
    mutating func receive(_ message: ControlMessage, number: Int64?) -> Bool {
        guard let id = attempts.last else { return false }
        if message.type == .ack {
            guard number == nil, acks + 1 == attempts.count, message.text("mid") == id,
                  message.number("seq") == Int64(attempts.count), message.number("gen") == request.read.scope.wipe,
                  let word = message.text("state"),
                  case .answer = LinkCall.answer(itemID: id, number: Int64(attempts.count), word: word,
                                                 code: message.text("code")) else { return false }
            acks += 1
            return true
        }
        let owner = request.access.owner
        guard number == 1, attempts.count == 2, reply == nil,
              let lookup = try? request.operation.request(id: id, pairing: owner.pairing),
              let result = try? AssistantOperationResult(reply: message, for: lookup,
                  assistant: request.directory.computer, pairing: owner.pairing),
              request.applied(result) else { return false }
        reply = result
        return true
    }

    private func queuedID(_ item: LinkJSON, number: Int64) -> String? {
        guard item.member("seq")?.integerValue == number,
              item.member("gen")?.integerValue == request.read.scope.wipe,
              item.member("kind")?.integerValue == Int64(LinkEnvelope.controlKind),
              let id = item.member("mid")?.stringValue,
              let uuid = UUID(uuidString: String(id.dropFirst(3))), id == "ao." + uuid.uuidString,
              uuid.uuidString != request.operation.operationID,
              let expected = try? request.operation.request(id: id, pairing: request.access.owner.pairing),
              let content = item.member("content")?.stringValue,
              content.utf8.elementsEqual(expected.encoded().utf8) else { return nil }
        return id
    }

    /// Called synchronously on host publication, before either item
    /// can disappear between two main-thread observations.
    mutating func observe(_ report: RemoteDesk.Report, stored: Int64, unanswered: Int,
                          bytes: [UInt8], journal: AssistantJournal) -> Bool {
        let owner = request.access.owner
        guard let file = try? LinkJSON.parse(bytes: bytes, maximumBytes: 65_535),
              file.member("assistant")?.stringValue == owner.scope.assistant,
              file.member("pairing")?.integerValue == owner.pairing,
              file.member("gen")?.integerValue == owner.scope.wipe, file.member("session")?.integerValue == 1,
              file.member("paired") == .bool(true), file.member("have")?.integerValue == stored,
              stored == (report.operations.receipt == nil ? 0 : 1),
              let next = file.member("next")?.integerValue, (1...3).contains(next),
              let items = file.member("items")?.arrayValue, items.count == unanswered, unanswered <= 1,
              report.operations.access?.owner == owner, report.scope == owner.scope else { return false }

        var ids = attempts
        var reading = progress
        if let item = items.first {
            guard let id = queuedID(item, number: next - 1) else { return false }
            if outstanding {
                guard id == ids.last else { return false }
            } else {
                guard ids.count < intents, acks == ids.count, !ids.contains(id), stored == 0,
                      report.operations.pending?.json == request.operation.json,
                      !report.operations.retryable else { return false }
                ids.append(id)
                if ids.count == 2 { reading = WaitingProgress(request) }
            }
        } else if acks != ids.count { return false }
        guard next == Int64(ids.count + 1) else { return false }

        var expected = AssistantJournal(owner: owner)
        do {
            try expected.observe(request.directory)
            if let result = report.operations.receipt {
                guard ids.count == 2, result == reply else { return false }
                expected.receipt = result
                expected.advance(to: result.revision)
                if let directory = report.operations.directory { try expected.observe(directory) }
            } else if !ids.isEmpty {
                expected.pending = request.operation
                expected.attempts = ids
                guard report.operations.retryable == items.isEmpty else { return false }
            } else if report != request.before { return false }
        } catch { return false }
        guard journal == expected, journal.pending?.json == expected.pending?.json,
              report == reading.last || reading.observe(report, stored: stored, unanswered: unanswered)
        else { return false }
        progress = reading
        outstanding = !items.isEmpty
        attempts = ids
        return true
    }

    func confirms(_ report: RemoteDesk.Report) -> Bool {
        intents == 2 && acks == 2 && !outstanding && reply != nil && report.operations.receipt == reply &&
            progress.confirms(report)
    }
}

private extension RecoveryProgress {
    /// The socket sees encrypted publishes. Only the peer can compare their
    /// contents and establish that the second wrap arrived during activation.
    /// Here both wraps must belong to the same single outstanding journal item.
    struct Traffic {
        enum Mode { case original, resend }
        let mode: Mode
        let initialSends = 6  // Pair, hello, reconcile, state and two probes.
        private(set) var durableSends = 0
        private var firstWrap: String?
        private enum Phase { case initial, sent, resent, progressing, retired, lookup }
        private var phase = Phase.initial

        init(_ mode: Mode) { self.mode = mode }

        mutating func sent(_ wrapID: String, progress: RecoveryProgress?) -> Bool {
            let next = durableSends + 1
            switch mode {
            case .original:
                let limit = initialSends + (progress?.queuedCount ?? 0) + (progress?.reply == nil ? 0 : 3)
                guard next <= limit else { return false }
            case .resend:
                switch next {
                case 1...6:
                    guard progress == nil else { return false }
                case 7:
                    guard phase == .initial, progress?.firstPending == true else { return false }
                    firstWrap = wrapID
                    phase = .sent
                case 8:
                    guard phase == .sent, let firstWrap, wrapID != firstWrap,
                          progress?.firstPending == true else { return false }
                    phase = .resent
                case 9:
                    guard phase == .retired, let progress, progress.intents == 2, progress.queuedCount == 2,
                          progress.outstanding, progress.acks == 1, progress.reply == nil else { return false }
                    phase = .lookup
                case 10...12:
                    guard phase == .lookup, progress?.reply != nil else { return false }
                default: return false
                }
            }
            durableSends = next
            return true
        }

        /// Called only on authenticated operation traffic. Progress is a
        /// nonterminal Link outcome and must never consume the first ack.
        mutating func receive(_ frame: LinkEnvelope, stored: Bool, progress: inout RecoveryProgress) -> Bool {
            guard stored, frame.generation == nil, frame.acknowledges == nil,
                  case .control(let message) = frame.body else { return false }
            if mode == .original {
                return durableSends >= initialSends + progress.queuedCount &&
                    progress.receive(message, number: frame.number)
            }
            guard frame.role == nil, frame.originDevice == nil, frame.part == nil, frame.attachedTo == nil,
                  frame.fileName == nil, frame.fileClass == nil, let id = progress.attempts.last else { return false }
            if frame.number != nil {
                guard phase == .lookup, frame.messageID != nil, message.transport(sentBy: .assistant) == .numbered
                else { return false }
                return progress.receive(message, number: frame.number)
            }
            guard frame.messageID == nil, message.type == .ack, message.transport(sentBy: .assistant) == .durable,
                  let word = message.text("state") else { return false }
            let sequence = Int64(progress.queuedCount)
            var fields: [LinkJSON.Member] = [
                .init("mid", .string(id)), .init("gen", .integer(progress.request.read.scope.wipe)),
                .init("seq", .integer(sequence)), .init("state", .string(word))
            ]
            if phase == .lookup {
                fields += [.init("ok", .bool(true)), .init("code", .string("applied"))]
                guard word == "result", message == (try? ControlMessage(.ack, fields)),
                      LinkCall.answer(itemID: id, number: sequence, word: word, code: message.text("code")) ==
                        .answer(itemID: id, number: 2, state: .accepted, code: nil) else { return false }
                return progress.receive(message, number: nil)
            }
            guard durableSends == 8, progress.firstPending, message == (try? ControlMessage(.ack, fields))
            else { return false }
            switch phase {
            case .resent:
                guard word == "in_progress",
                      LinkCall.answer(itemID: id, number: sequence, word: word, code: nil) == .other else { return false }
                phase = .progressing
            case .progressing:
                guard word == "uncertain",
                      LinkCall.answer(itemID: id, number: sequence, word: word, code: nil) ==
                        .answer(itemID: id, number: 1, state: .unknown, code: ChatRow.uncertain),
                      progress.receive(message, number: nil) else { return false }
                phase = .retired
            default: return false
            }
            return true
        }

        var held: Bool {
            switch mode {
            case .original: return durableSends == initialSends + 1
            case .resend: return durableSends == 8 && phase == .retired
            }
        }

        var complete: Bool {
            switch mode {
            case .original: return durableSends == initialSends + 2 + 3
            case .resend: return durableSends == 12 && phase == .lookup
            }
        }
    }

    var firstPending: Bool {
        intents == 1 && queuedCount == 1 && acks == 0 && outstanding && reply == nil &&
            progress.last.operations.pending?.json == request.operation.json && !progress.last.operations.retryable
    }

    /// Link need not publish a changed snapshot for a nonterminal ack.
    /// Recheck the memory file before forwarding each first-item answer.
    func stillQueued(_ bytes: [UInt8]) -> Bool {
        guard firstPending, WaitingRequest.queued(bytes, operation: request.operation, owner: request.access.owner),
              let saved = LinkFileProbe.read(bytes), saved.paired, saved.have == 0 else { return false }
        return saved.duties.isEmpty && saved.items.first?.itemID == attempts.first
    }
}

final class ComputerLoopbackTests: XCTestCase {
    private let now: Int64 = 1_800_000_000
    private let local = "ws://127.0.0.1:23456/"

    private func sample(_ relays: [String], name: String = "First", lifetime: Int64 = 60) -> [UInt8] {
        do {
            let key = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
            let offer = try PairingOffer(assistant: key, relays: relays,
                secret: Array(repeating: 7, count: PairingOffer.secretBytes), name: name, expiresAt: now + lifetime)
            return Array(try offer.payload().utf8)
        } catch {
            XCTFail("Could not construct synthetic input")
            return []
        }
    }

    func testOnlyBoundedSingleLinkRegularFileIsEligible() {
        var file = stat()
        file.st_mode = mode_t(S_IFREG)
        file.st_nlink = 1
        file.st_size = off_t(PairingOffer.maximumPayloadBytes)
        XCTAssertTrue(LoopbackOffer.admissible(file))
        let entry = file
        XCTAssertTrue(LoopbackOffer.unchanged(entry, file))
        file.st_ino += 1
        XCTAssertFalse(LoopbackOffer.unchanged(entry, file))
        file = entry
        file.st_ctimespec.tv_nsec += 1
        XCTAssertFalse(LoopbackOffer.unchanged(entry, file))
        file = entry
        file.st_size += 1
        XCTAssertFalse(LoopbackOffer.admissible(file))
        file.st_size = 0
        XCTAssertFalse(LoopbackOffer.admissible(file))
        file.st_size = 1
        file.st_nlink = 2
        XCTAssertFalse(LoopbackOffer.admissible(file))
        file.st_nlink = 1
        for kind in [S_IFLNK, S_IFDIR, S_IFIFO, S_IFSOCK, S_IFCHR] {
            file.st_mode = mode_t(kind)
            XCTAssertFalse(LoopbackOffer.admissible(file))
        }
    }

    func testCanonicalSingleOfferAndPairingWindow() {
        for port in [1024, 65535] {
            for lifetime in [Int64(1), PairingOffer.lifetimeSeconds] {
                let bytes = sample(["ws://127.0.0.1:\(port)/"], lifetime: lifetime)
                let accepted = LoopbackOffer(bytes, now: now)
                XCTAssertTrue(accepted?.relay.port == port && accepted?.payload.utf8.elementsEqual(bytes) == true)
            }
        }
        for lifetime in [Int64(-1), Int64(0), PairingOffer.lifetimeSeconds + 1] {
            XCTAssertTrue(LoopbackOffer(sample([local], lifetime: lifetime), now: now) == nil)
        }
        for name in ["", "first", "First ", "First\n"] {
            XCTAssertTrue(LoopbackOffer(sample([local], name: name), now: now) == nil)
        }
    }

    func testRefusesDecoratedMalformedAndNoncanonicalBytes() {
        let bytes = sample([local])
        let text = String(decoding: bytes, as: UTF8.self)
        let malformed: [[UInt8]] = [[], [0xff], [0xef, 0xbb, 0xbf] + bytes, [32] + bytes, bytes + [10],
            bytes + [0], bytes + bytes, Array(repeating: 65, count: PairingOffer.maximumPayloadBytes + 1),
            Array(text.replacingOccurrences(of: "23456", with: "02345").utf8),
            Array(text.replacingOccurrences(of: "%2F", with: "%2f").utf8),
            Array(text.replacingOccurrences(of: "%2F&s=", with: "&s=").utf8)]
        for input in malformed {
            XCTAssertTrue(LoopbackOffer(input, now: now) == nil)
        }
    }

    private var alternatives: [String] {
        ["ws://localhost:23456/", "ws://127.0.0.2:23456/", "ws://127.1:23456/",
         "ws://127.0.0.1.example:23456/", "ws://0.0.0.0:23456/", "ws://127.0.0.1:1023/",
         "wss://127.0.0.1:23456/", local + "path", local + "?q=1"]
    }

    func testRefusesAlternateRelaysAndOrdinaryPairingDefaults() {
        for relay in alternatives {
            XCTAssertTrue(LoopbackOffer(sample([relay]), now: now) == nil)
        }
        for relays in [[local, "ws://127.0.0.1:23457/"], LinkRelays.defaults] {
            let bytes = sample(relays)
            XCTAssertTrue((try? PairingOffer(payload: String(decoding: bytes, as: UTF8.self))) != nil)
            XCTAssertTrue(LoopbackOffer(bytes, now: now) == nil)
        }
    }

    func testDiscoveryRequiresOnlyTheOfferedMain() {
        guard let offer = LoopbackOffer(sample([local]), now: now) else { return XCTFail("Missing control") }
        func directory(_ key: LinkPublicKey, name: String = "First", extra: Bool = false) throws -> ComputerDirectory {
            let main = try AssistantIdentity(id: "default", generation: "primary", key: key)
            var entries = [try ComputerDirectory.Entry(identity: main, character: .bree, name: name, state: .free)]
            if extra {
                let other = try AssistantIdentity(id: "work", generation: "second", key: nil)
                entries.append(try .init(identity: other, character: .ginger, name: "Work", state: .off))
            }
            return try ComputerDirectory(computer: key, revision: 1, name: "Desktop", reason: nil, entries: entries)
        }
        do {
            let foreign = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
            let expected = try directory(offer.main)
            let others = try [directory(foreign), directory(offer.main, name: "Other"), directory(offer.main, extra: true)]
            XCTAssertTrue(offer.matches(expected))
            XCTAssertFalse(offer.matches(nil))
            for other in others { XCTAssertFalse(offer.matches(other)) }
        } catch {
            XCTFail("Invalid discovery control")
        }
    }

    func testReconnectCannotChangePinOrReopenAfterShutdown() {
        guard let offer = LoopbackOffer(sample([local]), now: now) else { return XCTFail("Missing control") }
        for other in alternatives + ["ws://127.0.0.1:23457/"] {
            guard let address = RelayAddress(other) else { return XCTFail("Invalid control") }
            let sockets = PinnedSockets(offer) { port, deliver in
                XCTAssertTrue(port == 23456)
                _ = deliver(.opened)
                return NullRelaySocket()
            }
            for _ in 0..<2 {
                sockets.open(offer.relay) { event in
                    if case .opened = event { return true }
                    XCTFail("Pinned open refused")
                    return false
                }.close()
            }
            let refuse: PinnedSockets.Delivery = { event in
                if case .closed = event { return true }
                XCTFail("Unexpected dial")
                return false
            }
            sockets.open(address, deliver: refuse).close()
            XCTAssertTrue(sockets.rejected)
            sockets.open(offer.relay, deliver: refuse).close()
            sockets.shutdown()
        }
        let stopped = PinnedSockets(offer) { _, _ in XCTFail("Dial after shutdown"); return NullRelaySocket() }
        stopped.shutdown()
        stopped.open(offer.relay) { _ in true }.close()
        XCTAssertTrue(stopped.rejected)
    }

    func testPassivePairingAndStaleOrForeignStateCannotConfirmRefresh() {
        let scope = ChatScope(assistant: "main", device: "phone", wipe: 0)
        let read = StateRead(scope: scope, previous: "before", since: 20)
        var desk = RemoteDesk()
        desk.turn(to: scope)
        XCTAssertFalse(read.confirmed(by: desk.report))
        func answer(_ id: String) -> ControlMessage? {
            try? ControlMessage(.state, [.init("id", .string(id)), .init("v", .integer(1)),
                .init("sections", .object([.init("status", .object([.init("activity", .string("idle"))]))]))])
        }
        guard let first = answer("before"), let next = answer("after") else { return XCTFail("Invalid control") }
        desk.asking("before", now: 10)
        XCTAssertFalse(desk.took(state: next, now: 20))
        XCTAssertTrue(desk.took(state: first, now: 21))
        XCTAssertFalse(read.confirmed(by: desk.report))
        desk.asking("after", now: 22)
        XCTAssertFalse(read.confirmed(by: desk.report))
        XCTAssertTrue(desk.took(state: next, now: 23))
        XCTAssertTrue(read.confirmed(by: desk.report))
        XCTAssertFalse(StateRead(scope: scope, previous: "before", since: 23).confirmed(by: desk.report))
        var other = scope
        other.wipe += 1
        XCTAssertFalse(StateRead(scope: other, previous: "before", since: 20).confirmed(by: desk.report))
    }
}

// Value-only controls. These readings never enter a host, router or model.
extension ComputerLoopbackTests {
    private func declineReadings() throws -> (DeclineRequest, RemoteDesk.Report, RemoteDesk.Report) {
        let offer = try XCTUnwrap(LoopbackOffer(sample([local]), now: now))
        let contract = try DeclineContract(main: offer.main)
        let scope = ChatScope(assistant: offer.main.hex, device: "phone", wipe: 0)
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: 1)))
        func reading(_ id: String, at time: Int64) -> RemoteDesk.Report {
            desk.refresh()
            var report = RemoteDesk.Report()
            report.scope = scope
            report.operations.access = desk.report.access
            report.operations.directory = contract.directory
            report.operations.picker = contract.picker
            report.state = RemoteState(id: id, version: 1, status: .init(working: true))
            report.stateAskedAt = time
            report.stateAt = time + 1
            return report
        }
        let before = reading("before", at: 10)
        let operation = try AssistantOperation(operationID: "one", computer: offer.main,
            target: contract.picker.context.target, revision: 1, action: .create(name: "Work", character: .ginger, choice: nil))
        let request = try XCTUnwrap(DeclineRequest(contract, before: before, operation: operation, since: 20))
        var after = reading("after", at: 21)
        after.operations.receipt = try AssistantOperationResult(for: operation, code: .nameTaken)
        return (request, before, after)
    }

    func testDeclineOfflineOnlyDisplayedInheritedCreate() throws {
        let (request, _, after) = try declineReadings()
        let op = request.operation
        XCTAssertTrue(request.accepts(.submit(op), using: request.access))
        XCTAssertFalse(request.accepts(.submit(op), using: try XCTUnwrap(after.operations.access)))
        XCTAssertFalse(request.accepts(.retry(operationID: op.operationID), using: request.access))
        XCTAssertFalse(request.accepts(.refresh, using: request.access))
        let selection = try PickerSelection(provider: "chatgpt", model: "small", effort: .high)
        let choice = try AssistantOperation.Choice(basis: request.contract.picker.context.basis, selection: selection)
        let other: [AssistantOperation.Action] = [
            .create(name: "Other", character: .ginger, choice: nil),
            .create(name: "Work", character: .tofu, choice: nil),
            .create(name: "Work", character: .ginger, choice: choice),
            .edit(name: "Work", character: nil)
        ]
        for action in other {
            let changed = try AssistantOperation(operationID: op.operationID, computer: op.computer,
                target: op.target, revision: op.revision, action: action)
            XCTAssertFalse(request.contract.permits(changed))
            XCTAssertFalse(request.accepts(.submit(changed), using: request.access))
        }
    }

    func testDeclineOfflineReadOnlyDiscoveryCannotAuthorizeCreation() throws {
        let (request, before, _) = try declineReadings()
        let directory = request.contract.directory
        let offer = try XCTUnwrap(LoopbackOffer(sample([local]), now: now))
        var legacy = before
        legacy.operations.picker = nil
        XCTAssertFalse(request.contract.complete(legacy))
        legacy.operations.directory = try ComputerDirectory(computer: directory.computer, revision: 1,
            name: "Desktop", reason: .unavailable, entries: directory.entries)
        XCTAssertTrue(offer.matches(legacy.operations.directory))
        legacy.operations.picker = before.operations.picker
        XCTAssertTrue(DeclineRequest(request.contract, before: legacy, operation: request.operation, since: 20) == nil)
    }

    func testDeclineOfflineRequiresMatchingTerminalRefusal() throws {
        let (request, before, after) = try declineReadings()
        XCTAssertTrue(request.settled(by: after))
        XCTAssertFalse(request.settled(by: before))
        let op = request.operation
        let other = try AssistantOperation(operationID: "two", computer: op.computer, target: op.target,
                                           revision: op.revision, action: op.action)
        XCTAssertFalse(request.accepts(.submit(other), using: request.access))
        let extra = try AssistantIdentity(id: "work", generation: "second", key: nil)
        var changed = after
        changed.operations.receipt = nil
        XCTAssertFalse(request.settled(by: changed))
        for receipt in try [AssistantOperationResult(for: other, code: .nameTaken),
                            AssistantOperationResult(for: op, code: .failed),
                            AssistantOperationResult(for: op, code: .applied, resolved: extra, revision: 2)] {
            changed.operations.receipt = receipt
            XCTAssertFalse(request.settled(by: changed))
        }
        changed = after
        changed.operations.pending = op
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        changed.operations.retryable = true
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        changed.operations.enrolling = extra
        XCTAssertFalse(request.settled(by: changed))
    }

    func testDeclineOfflineRequiresFreshStateAndUnchangedDiscovery() throws {
        let (request, before, after) = try declineReadings()
        var changed = after
        changed.state = before.state
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        changed.stateAskedAt = 19
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        changed.operations.access = request.access
        XCTAssertFalse(request.settled(by: changed))
        var foreign = AssistantDesk()
        foreign.restore(AssistantJournal(owner: .init(scope: request.access.owner.scope, pairing: 2)))
        foreign.refresh()
        changed.operations.access = foreign.report.access
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        changed.operations.refreshing = true
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        let directory = request.contract.directory
        changed.operations.directory = try ComputerDirectory(computer: directory.computer, revision: 2,
            name: directory.name, reason: nil, entries: directory.entries)
        XCTAssertFalse(request.settled(by: changed))
        changed = after
        let picker = request.contract.picker
        let basis = try PickerBasis(computer: directory.computer, target: picker.context.target,
                                    basis: String(repeating: "b", count: 64))
        changed.operations.picker = try PickerSnapshot(context: basis, providers: picker.providers, active: picker.active)
        XCTAssertFalse(request.settled(by: changed))
    }

    func testDeclineOfflineRequiresPendingThenReceiptThenState() throws {
        let (request, before, after) = try declineReadings()
        var pending = before
        pending.operations.pending = request.operation
        var asking = before
        asking.operations = after.operations
        asking.asking = true
        var progress = DeclineRequest.Progress()
        XCTAssertFalse(progress.confirms(request, in: after))
        var early = progress
        XCTAssertFalse(early.observe(asking, for: request))
        XCTAssertTrue(progress.observe(pending, for: request))
        var skipped = progress
        XCTAssertFalse(skipped.observe(after, for: request))
        XCTAssertTrue(progress.observe(asking, for: request))
        XCTAssertFalse(progress.confirms(request, in: asking))
        XCTAssertTrue(progress.observe(after, for: request))
        XCTAssertTrue(progress.confirms(request, in: after))
        XCTAssertFalse(progress.observe(pending, for: request))
    }
}

// Value-only controls. None of these synthetic reports or results are
// available to the scanner, host or presenter in the joined exercise.
private struct WaitingReadings {
    let request: WaitingRequest
    let pending: RemoteDesk.Report
    let receipt: RemoteDesk.Report
    let after: RemoteDesk.Report
    let result: AssistantOperationResult
    let work: ComputerDirectory.Entry

    var asking: RemoteDesk.Report {
        var report = receipt
        report.asking = true
        return report
    }

    init() throws {
        let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let scope = ChatScope(assistant: main.hex, device: "phone", wipe: 3)
        let identity = try AssistantIdentity(id: "default", generation: "initial-7", key: main)
        let first = try ComputerDirectory.Entry(identity: identity, character: .bree, name: "First", state: .free)
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: 5)))
        desk.refresh()
        var report = RemoteDesk.Report()
        report.scope = scope
        report.state = RemoteState(id: "before", version: 1, status: .init(working: false))
        report.stateAskedAt = 10
        report.stateAt = 11
        report.operations.access = desk.report.access
        report.operations.directory = try ComputerDirectory(computer: main, revision: 17, name: "Desktop",
                                                             reason: nil, entries: [first])
        report.operations.picker = try WaitingRequest.picker(main, identity)
        let operation = try AssistantOperation(operationID: "12345678-0000-4000-8000-000000000001",
            computer: main, target: identity, revision: 17, action: .create(name: "Work", character: .ginger, choice: nil))
        request = try XCTUnwrap(WaitingRequest(main: main, before: report, operation: operation, since: 20))
        report.operations.pending = operation
        pending = report
        let extra = try AssistantIdentity(id: "extra-2", generation: "added-9", key: nil)
        work = try .init(identity: extra, character: .ginger, name: "Work", state: .off)
        result = try AssistantOperationResult(for: operation, code: .applied, resolved: extra, revision: 18)
        desk.refresh()
        report.operations = desk.report
        report.operations.receipt = result
        receipt = report
        report.state = RemoteState(id: "after", version: 1, status: .init(working: false))
        report.stateAskedAt = 21
        report.stateAt = 22
        report.operations.refreshing = false
        report.operations.directory = try ComputerDirectory(computer: main, revision: 18, name: "Desktop",
                                                             reason: nil, entries: [first, work])
        report.operations.picker = request.before.operations.picker
        after = report
    }
}

extension ComputerLoopbackTests {
    func testWaitingOfflineOnlyCurrentDisplayedInheritedRequest() throws {
        let readings = try WaitingReadings()
        let request = readings.request
        let op = request.operation
        let before = request.before
        func eligible(_ report: RemoteDesk.Report, _ operation: AssistantOperation) -> Bool {
            WaitingRequest(main: op.computer, before: report, operation: operation, since: 20) != nil
        }
        XCTAssertTrue(request.accepts(.submit(op), using: request.access, in: before))
        XCTAssertFalse(request.accepts(.retry(operationID: op.operationID), using: request.access, in: before))
        XCTAssertFalse(request.accepts(.refresh, using: request.access, in: before))
        XCTAssertFalse(request.accepts(.submit(op), using: request.access, in: readings.pending))
        let rotated = try XCTUnwrap(readings.receipt.operations.access)
        XCTAssertFalse(request.accepts(.submit(op), using: rotated, in: before))
        let replacement = try AssistantIdentity(id: "default", generation: "replacement", key: op.computer)
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
            selection: PickerSelection(provider: "chatgpt", model: "small", effort: .high))
        func changed(_ action: AssistantOperation.Action, target: AssistantIdentity? = nil,
                     revision: Int64 = 17) throws -> AssistantOperation {
            try AssistantOperation(operationID: op.operationID, computer: op.computer, target: target ?? op.target,
                                   revision: revision, action: action)
        }
        for other in try [changed(op.action, target: replacement), changed(op.action, revision: 16),
                          changed(.create(name: "Other", character: .ginger, choice: nil)),
                          changed(.create(name: "Work", character: .tofu, choice: nil)),
                          changed(.create(name: "Work", character: .ginger, choice: choice)),
                          changed(.edit(name: "Work", character: nil))] {
            XCTAssertFalse(eligible(before, other))
            XCTAssertFalse(request.accepts(.submit(other), using: request.access, in: before))
        }
        var legacy = before
        legacy.operations.picker = nil
        XCTAssertFalse(eligible(legacy, op))
        legacy.operations.picker = try WaitingRequest.picker(op.computer, replacement)
        XCTAssertFalse(eligible(legacy, op))
        legacy = before
        legacy.operations.directory = try ComputerDirectory(computer: op.computer, revision: 17, name: "Desktop",
                                                            reason: .unavailable, entries: request.directory.entries)
        XCTAssertFalse(eligible(legacy, op))
        for row in try [ComputerDirectory.Entry(identity: op.target, character: .bree, name: "Other", state: .free),
                        ComputerDirectory.Entry(identity: op.target, character: .tofu, name: "First", state: .free),
                        ComputerDirectory.Entry(identity: op.target, character: .bree, name: "First", state: .off)] {
            legacy.operations.directory = try ComputerDirectory(computer: op.computer, revision: 17, name: "Desktop",
                                                                reason: nil, entries: [row])
            XCTAssertFalse(eligible(legacy, op))
        }
        XCTAssertFalse(eligible(readings.pending, op))
        XCTAssertFalse(eligible(readings.after, op))
    }

    func testWaitingOfflineNumberedItemBindsAttemptPairingAndWipe() throws {
        let request = try WaitingReadings().request
        let op = request.operation
        let owner = request.access.owner
        let attempt = "ao.12345678-0000-4000-8000-000000000002"
        func queued(id: String, command: String? = nil, wipe: Int64 = 3, pairing: Int64 = 5,
                    number: Int64 = 1) throws -> Bool {
            let content = try op.request(id: command ?? id, pairing: pairing).encoded()
            let item = LinkJSON.object([.init("seq", .integer(number)), .init("gen", .integer(wipe)),
                .init("mid", .string(id)), .init("kind", .integer(Int64(LinkEnvelope.controlKind))),
                .init("content", .string(content))])
            let doc = LinkJSON.object([.init("assistant", .string(op.computer.hex)), .init("pairing", .integer(5)),
                .init("gen", .integer(3)), .init("session", .integer(1)), .init("next", .integer(2)),
                .init("items", .array([item]))])
            return WaitingRequest.queued(Array(doc.encoded().utf8), operation: op, owner: owner)
        }
        XCTAssertTrue(try queued(id: attempt))
        XCTAssertFalse(try queued(id: "ao." + op.operationID))
        XCTAssertFalse(try queued(id: attempt, command: "ao." + op.operationID))
        XCTAssertFalse(try queued(id: attempt, wipe: 4))
        XCTAssertFalse(try queued(id: attempt, pairing: 6))
        XCTAssertFalse(try queued(id: attempt, number: 2))
    }

    func testWaitingOfflineRequiresOneMatchingAppliedReceiptWithoutKey() throws {
        let readings = try WaitingReadings()
        let request = readings.request
        let op = request.operation
        let other = try AssistantOperation(operationID: "12345678-0000-4000-8000-000000000003",
            computer: op.computer, target: op.target, revision: op.revision, action: op.action)
        let extra = readings.work.identity
        let key = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let keyed = try AssistantIdentity(id: extra.id, generation: extra.generation, key: key)
        let foreign = try AssistantOperation(operationID: op.operationID, computer: key,
            target: AssistantIdentity(id: "default", generation: op.target.generation, key: key),
            revision: op.revision, action: op.action)
        var progress = WaitingProgress(request)
        XCTAssertNil(WaitingRequest(main: key, before: request.before, operation: foreign, since: 20))
        XCTAssertFalse(request.accepts(.submit(other), using: request.access, in: request.before))
        XCTAssertFalse(progress.observe(readings.receipt, stored: 1, unanswered: 0))
        var wrong = readings.pending
        wrong.operations.pending = other
        XCTAssertFalse(progress.observe(wrong, stored: 0, unanswered: 1))
        XCTAssertTrue(progress.observe(readings.pending, stored: 0, unanswered: 1))
        for result in try [AssistantOperationResult(for: op, code: .nameTaken),
                           AssistantOperationResult(for: op, code: .failed),
                           AssistantOperationResult(for: other, code: .applied, resolved: extra, revision: 18),
                           AssistantOperationResult(for: foreign, code: .applied, resolved: extra, revision: 18),
                           AssistantOperationResult(for: op, code: .applied, resolved: keyed, revision: 18),
                           AssistantOperationResult(for: op, code: .applied, resolved: extra, revision: 19)] {
            wrong = readings.receipt
            wrong.operations.receipt = result
            XCTAssertFalse(progress.observe(wrong, stored: 1, unanswered: 0))
        }
        wrong = readings.receipt
        wrong.operations.access = request.access
        XCTAssertFalse(progress.observe(wrong, stored: 1, unanswered: 0))
        XCTAssertFalse(progress.observe(readings.receipt, stored: 0, unanswered: 0))
        XCTAssertFalse(progress.observe(readings.receipt, stored: 2, unanswered: 0))
        XCTAssertTrue(progress.observe(readings.receipt, stored: 1, unanswered: 0))
        XCTAssertFalse(progress.observe(readings.receipt, stored: 1, unanswered: 0))
        XCTAssertFalse(progress.confirms(readings.receipt))
    }

    func testWaitingOfflineOnlyExactOffMemberAndOriginalMain() throws {
        let readings = try WaitingReadings()
        let request = readings.request
        let main = request.directory.computer
        let first = try XCTUnwrap(request.directory.entries.first)
        let extra = readings.work.identity
        func matches(_ rows: [ComputerDirectory.Entry], revision: Int64 = 18, name: String = "Desktop") throws -> Bool {
            let next = try ComputerDirectory(computer: main, revision: revision, name: name, reason: nil, entries: rows)
            return request.rediscovered(next, result: readings.result)
        }
        let rows = [first, readings.work]
        XCTAssertTrue(try matches(rows))
        XCTAssertFalse(try matches([first]))
        XCTAssertFalse(try matches(rows, revision: 17))
        XCTAssertFalse(try matches(rows, revision: 19))
        XCTAssertFalse(try matches(rows, name: "Other"))
        let replaced = try AssistantIdentity(id: "default", generation: "replacement", key: main)
        XCTAssertFalse(try matches([.init(identity: replaced, character: .bree, name: "First", state: .free), readings.work]))
        let third = try AssistantIdentity(id: "other", generation: "third", key: nil)
        XCTAssertFalse(try matches(rows + [.init(identity: third, character: .tofu, name: "Other", state: .off)]))
        let key = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        for target in try [AssistantIdentity(id: extra.id, generation: "replacement", key: nil),
                           AssistantIdentity(id: "other", generation: extra.generation, key: nil),
                           AssistantIdentity(id: extra.id, generation: extra.generation, key: key)] {
            XCTAssertFalse(try matches([first, .init(identity: target, character: .ginger, name: "Work", state: .off)]))
        }
        XCTAssertFalse(try matches([first, .init(identity: extra, character: .ginger, name: "Other", state: .off)]))
        XCTAssertFalse(try matches([first, .init(identity: extra, character: .tofu, name: "Work", state: .off)]))
        for state in [ComputerDirectory.State.free, .working, .unknown] {
            XCTAssertFalse(try matches([first, .init(identity: extra, character: .ginger, name: "Work", state: state)]))
        }
    }

    func testWaitingOfflineFreshStateAndDiscoveryInEitherOrder() throws {
        let readings = try WaitingReadings()
        var progress = WaitingProgress(readings.request)
        XCTAssertTrue(progress.observe(readings.pending, stored: 0, unanswered: 1))
        var ack = readings.pending
        ack.operations.retryable = true
        XCTAssertTrue(progress.observe(ack, stored: 0, unanswered: 0))
        XCTAssertFalse(progress.confirms(ack))
        XCTAssertTrue(progress.observe(readings.receipt, stored: 1, unanswered: 0))
        XCTAssertFalse(progress.observe(readings.after, stored: 1, unanswered: 0))
        XCTAssertTrue(progress.observe(readings.asking, stored: 1, unanswered: 0))
        var stateFirst = readings.after
        stateFirst.operations = readings.receipt.operations
        var directoryFirst = readings.asking
        directoryFirst.operations = readings.after.operations
        for partial in [stateFirst, directoryFirst] {
            var branch = progress
            XCTAssertTrue(branch.observe(partial, stored: 1, unanswered: 0))
            XCTAssertFalse(branch.confirms(partial))
            XCTAssertTrue(branch.observe(readings.after, stored: 1, unanswered: 0))
            XCTAssertTrue(branch.confirms(readings.after))
            XCTAssertFalse(branch.observe(readings.after, stored: 1, unanswered: 0))
            XCTAssertFalse(branch.observe(readings.asking, stored: 1, unanswered: 0))
            XCTAssertFalse(branch.observe(readings.pending, stored: 0, unanswered: 1))
            var replay = readings.after
            replay.state?.id = "again"
            XCTAssertFalse(branch.observe(replay, stored: 1, unanswered: 0))
        }
    }

    func testWaitingOfflineRejectsStaleForeignOrEnrollmentEvidence() throws {
        let readings = try WaitingReadings()
        var progress = WaitingProgress(readings.request)
        XCTAssertTrue(progress.observe(readings.pending, stored: 0, unanswered: 1))
        XCTAssertTrue(progress.observe(readings.asking, stored: 1, unanswered: 1))
        func rejects(_ change: (inout RemoteDesk.Report) throws -> Void) rethrows {
            var report = readings.after
            try change(&report)
            var branch = progress
            XCTAssertFalse(branch.observe(report, stored: 1, unanswered: 0))
            XCTAssertFalse(branch.confirms(report))
        }
        rejects { $0.stateAskedAt = 19 }
        rejects { $0.stateAt = 20 }
        rejects { $0.state = readings.request.before.state }
        rejects { $0.scope?.wipe += 1 }
        rejects { $0.operations.pending = readings.request.operation }
        rejects { $0.operations.retryable = true }
        rejects { $0.operations.picker = nil }
        let picker = try XCTUnwrap(readings.after.operations.picker)
        let basis = try PickerBasis(computer: picker.context.computer, target: picker.context.target,
                                    basis: String(repeating: "b", count: 64))
        try rejects {
            $0.operations.picker = try PickerSnapshot(context: basis, providers: picker.providers, active: picker.active)
        }
        rejects { $0.operations.directory = readings.request.directory }
        rejects { $0.operations.enrolling = readings.work.identity }
        rejects { $0.operations.enrollmentResult = readings.result }
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: readings.request.access.owner))
        desk.refresh()
        rejects { $0.operations.access = desk.report.access }
        desk.restore(AssistantJournal(owner: .init(scope: readings.request.read.scope, pairing: 6)))
        desk.refresh()
        rejects { $0.operations.access = desk.report.access }
        let changed = try AssistantIdentity(id: "other", generation: "other", key: nil)
        try rejects {
            $0.operations.receipt = try AssistantOperationResult(for: readings.request.operation, code: .applied,
                                                               resolved: changed, revision: 18)
        }
        XCTAssertTrue(progress.observe(readings.after, stored: 1, unanswered: 0))
        XCTAssertTrue(progress.confirms(readings.after))
    }
}

/// Fixed in-memory documents for the evidence checks only. The joined
/// exercise gets every document, ack and reply from the real exchange.
private struct RecoveryReadings {
    let base: WaitingReadings
    let first = "ao.12345678-0000-4000-8000-00000000000A"
    let second = "ao.12345678-0000-4000-8000-00000000000B"
    var request: WaitingRequest { base.request }
    var held: RemoteDesk.Report {
        var report = base.pending
        report.operations.retryable = true
        return report
    }

    init() throws { base = try WaitingReadings() }

    func ack(_ id: String, _ sequence: Int64) throws -> ControlMessage {
        try ControlMessage(.ack, [.init("mid", .string(id)), .init("seq", .integer(sequence)),
            .init("gen", .integer(3)), .init("state", .string("result")), .init("ok", .bool(true)),
            .init("code", .string("applied"))])
    }

    func reply(_ id: String, pairing: Int64 = 5) throws -> ControlMessage {
        try base.result.reply(to: request.operation.request(id: id, pairing: pairing))
    }

    func observe(_ progress: inout RecoveryProgress, _ report: RemoteDesk.Report, ids: [String],
                 queued: Bool = false, operation: AssistantOperation? = nil, sequence: Int64? = nil,
                 pairing: Int64 = 5, session: Int64 = 1, wipe: Int64 = 3,
                 change: (inout AssistantJournal) -> Void = { _ in }) throws -> Bool {
        var journal = AssistantJournal(owner: request.access.owner)
        try journal.observe(request.directory)
        if let result = report.operations.receipt {
            journal.receipt = result
            journal.advance(to: result.revision)
            if let directory = report.operations.directory { try journal.observe(directory) }
        } else {
            journal.pending = report.operations.pending
            journal.attempts = ids
        }
        change(&journal)
        let stored: Int64 = report.operations.receipt == nil ? 0 : 1
        var items: [LinkJSON] = []
        if queued {
            let id = try XCTUnwrap(ids.last)
            let content = try (operation ?? request.operation).request(id: id, pairing: pairing).encoded()
            items.append(.object([.init("seq", .integer(sequence ?? Int64(ids.count))), .init("gen", .integer(wipe)),
                .init("mid", .string(id)), .init("kind", .integer(Int64(LinkEnvelope.controlKind))),
                .init("content", .string(content))]))
        }
        let file = LinkJSON.object([.init("assistant", .string(request.access.assistant)), .init("paired", .bool(true)),
            .init("pairing", .integer(pairing)), .init("gen", .integer(wipe)), .init("session", .integer(session)),
            .init("have", .integer(stored)), .init("next", .integer(Int64(ids.count + 1))), .init("items", .array(items))])
        return progress.observe(report, stored: stored, unanswered: items.count,
                                bytes: Array(file.encoded().utf8), journal: journal)
    }

    func interrupted() throws -> RecoveryProgress {
        var progress = RecoveryProgress(request)
        guard progress.admit(.submit(request.operation), using: request.access, in: request.before),
              try observe(&progress, base.pending, ids: [first], queued: true),
              try progress.receive(ack(first, 1), number: nil),
              try observe(&progress, held, ids: [first]), progress.held(held)
        else { throw TestFailure.injected }
        return progress
    }

    func lookup() throws -> RecoveryProgress {
        var progress = try interrupted()
        guard progress.admit(.retry(operationID: request.operation.operationID), using: request.access, in: held),
              try observe(&progress, base.pending, ids: [first, second], queued: true)
        else { throw TestFailure.injected }
        return progress
    }
}

extension ComputerLoopbackTests {
    func testRecoveryOfflineOnlyLookupCanSettleInEitherAckOrder() throws {
        let r = try RecoveryReadings()
        let ids = [r.first, r.second]
        for ackFirst in [false, true] {
            var progress = try r.lookup()
            if ackFirst {
                XCTAssertTrue(try progress.receive(r.ack(r.second, 2), number: nil))
                XCTAssertTrue(try r.observe(&progress, r.held, ids: ids))
            }
            XCTAssertTrue(try progress.receive(r.reply(r.second), number: 1))
            XCTAssertTrue(try r.observe(&progress, r.base.receipt, ids: ids, queued: !ackFirst))
            XCTAssertFalse(progress.confirms(r.base.receipt))
            if !ackFirst {
                XCTAssertTrue(try progress.receive(r.ack(r.second, 2), number: nil))
                XCTAssertTrue(try r.observe(&progress, r.base.receipt, ids: ids))
            }
            XCTAssertFalse(try r.observe(&progress, r.base.after, ids: ids))
            XCTAssertTrue(try r.observe(&progress, r.base.asking, ids: ids))
            XCTAssertTrue(try r.observe(&progress, r.base.after, ids: ids))
            XCTAssertTrue(progress.confirms(r.base.after))
            XCTAssertFalse(try progress.receive(r.reply(r.second), number: 1))
            XCTAssertFalse(try progress.receive(r.reply(r.second), number: 2))
        }
    }

    func testRecoveryOfflineAckOnlyNeverCompletesOrAuthorizesThirdAttempt() throws {
        let r = try RecoveryReadings()
        let request = r.request
        let retry = AssistantDesk.Intent.retry(operationID: request.operation.operationID)
        var progress = RecoveryProgress(request)
        XCTAssertTrue(progress.admit(.submit(request.operation), using: request.access, in: request.before))
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]))
        XCTAssertTrue(try r.observe(&progress, r.base.pending, ids: [r.first], queued: true))
        XCTAssertFalse(progress.admit(retry, using: request.access, in: r.held))
        XCTAssertFalse(try progress.receive(r.ack(r.second, 1), number: nil))
        XCTAssertFalse(try progress.receive(r.ack(r.first, 2), number: nil))
        XCTAssertTrue(try progress.receive(r.ack(r.first, 1), number: nil))
        XCTAssertFalse(progress.held(r.held))
        XCTAssertTrue(try r.observe(&progress, r.held, ids: [r.first]))
        XCTAssertTrue(progress.held(r.held))
        XCTAssertFalse(progress.confirms(r.held))
        XCTAssertFalse(progress.admit(.submit(request.operation), using: request.access, in: request.before))
        XCTAssertFalse(progress.admit(.retry(operationID: "different"), using: request.access, in: r.held))
        XCTAssertTrue(progress.admit(retry, using: request.access, in: r.held))
        XCTAssertFalse(progress.admit(retry, using: request.access, in: r.held))
        let ids = [r.first, r.second]
        XCTAssertTrue(try r.observe(&progress, r.base.pending, ids: ids, queued: true))
        XCTAssertTrue(try progress.receive(r.ack(r.second, 2), number: nil))
        XCTAssertTrue(try r.observe(&progress, r.held, ids: ids))
        XCTAssertFalse(progress.confirms(r.held))
        XCTAssertFalse(progress.held(r.held))
        XCTAssertFalse(progress.admit(retry, using: request.access, in: r.held))
        XCTAssertFalse(try r.observe(&progress, r.base.pending, ids: ids + ["ao.12345678-0000-4000-8000-00000000000C"],
                                     queued: true))
    }

    func testRecoveryOfflineRejectsUnsolicitedOrLateFirstSuccess() throws {
        let r = try RecoveryReadings()
        var progress = RecoveryProgress(r.request)
        XCTAssertFalse(try progress.receive(r.reply(r.first), number: 1))
        XCTAssertFalse(try r.observe(&progress, r.base.receipt, ids: []))
        progress = try r.interrupted()
        XCTAssertFalse(try progress.receive(r.reply(r.first), number: 1))
        XCTAssertFalse(try progress.receive(r.reply(r.second), number: 1))
        XCTAssertFalse(try r.observe(&progress, r.base.receipt, ids: [r.first]))
        progress = try r.lookup()
        XCTAssertFalse(try progress.receive(r.reply(r.first), number: 1))
        XCTAssertFalse(try progress.receive(r.reply(r.second, pairing: 6), number: 1))
        XCTAssertFalse(try progress.receive(r.reply(r.second), number: nil))
        XCTAssertFalse(try progress.receive(r.reply(r.second), number: 2))
        XCTAssertFalse(try r.observe(&progress, r.base.receipt, ids: [r.first, r.second], queued: true))
        XCTAssertFalse(progress.confirms(r.base.after))
    }

    func testRecoveryOfflineRequiresExactHeldJournalAndAuthority() throws {
        let r = try RecoveryReadings()
        let request = r.request
        var progress = try r.interrupted()
        let retry = AssistantDesk.Intent.retry(operationID: request.operation.operationID)
        var desk = AssistantDesk()
        for pairing: Int64 in [5, 6] {
            desk.restore(AssistantJournal(owner: .init(scope: request.read.scope, pairing: pairing)))
            desk.refresh()
            let access = try XCTUnwrap(desk.report.access)
            XCTAssertFalse(progress.admit(retry, using: access, in: r.held))
            var stale = r.held
            stale.operations.access = access
            XCTAssertFalse(try r.observe(&progress, stale, ids: [r.first]))
        }
        var foreign = r.held
        foreign.scope?.device = "other"
        XCTAssertFalse(try r.observe(&progress, foreign, ids: [r.first]))
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first], pairing: 6))
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first], session: 2))
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first], wipe: 4))
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]) { $0.attempts = [r.second] })
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]) { $0.attempts.append(r.first) })
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]) { $0.roster = nil })
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]) { $0.identity = r.base.work.identity })
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]) { $0.pending = nil })
        XCTAssertFalse(try r.observe(&progress, r.held, ids: [r.first]) { $0.receipt = r.base.result })
    }

    func testRecoveryOfflineRejectsReusedAttemptOrChangedOperation() throws {
        let r = try RecoveryReadings()
        let op = r.request.operation
        var progress = try r.interrupted()
        XCTAssertTrue(progress.admit(.retry(operationID: op.operationID), using: r.request.access, in: r.held))
        let ids = [r.first, r.second]
        for id in [r.first, r.second.lowercased(), "ao." + op.operationID, "ao.invalid"] {
            XCTAssertFalse(try r.observe(&progress, r.base.pending, ids: [r.first, id], queued: true))
        }
        XCTAssertFalse(try r.observe(&progress, r.base.pending, ids: ids, queued: true, sequence: 1))
        let other = try AssistantIdentity(id: "default", generation: "different", key: op.computer)
        let changed = try [
            AssistantOperation(operationID: "12345678-0000-4000-8000-000000000009", computer: op.computer,
                               target: op.target, revision: op.revision, action: op.action),
            AssistantOperation(operationID: op.operationID, computer: op.computer, target: other,
                               revision: op.revision, action: op.action),
            AssistantOperation(operationID: op.operationID, computer: op.computer, target: op.target,
                               revision: 18, action: op.action),
            AssistantOperation(operationID: op.operationID, computer: op.computer, target: op.target,
                               revision: op.revision, action: .create(name: "Other", character: .ginger, choice: nil))
        ]
        for substitution in changed {
            XCTAssertFalse(try r.observe(&progress, r.base.pending, ids: ids, queued: true, operation: substitution))
            XCTAssertFalse(try r.observe(&progress, r.base.pending, ids: ids, queued: true) { $0.pending = substitution })
        }
        XCTAssertTrue(try r.observe(&progress, r.base.pending, ids: ids, queued: true))
    }

    func testRecoveryOfflineRejectsStaleStateOrSubstitutedWork() throws {
        let r = try RecoveryReadings()
        let ids = [r.first, r.second]
        var progress = try r.lookup()
        XCTAssertTrue(try progress.receive(r.ack(r.second, 2), number: nil))
        XCTAssertTrue(try r.observe(&progress, r.held, ids: ids))
        XCTAssertTrue(try progress.receive(r.reply(r.second), number: 1))
        XCTAssertTrue(try r.observe(&progress, r.base.asking, ids: ids))
        var stale = r.base.after
        stale.state = r.request.before.state
        XCTAssertFalse(try r.observe(&progress, stale, ids: ids))
        stale = r.base.after
        stale.stateAskedAt = 19
        XCTAssertFalse(try r.observe(&progress, stale, ids: ids))
        var changed = r.base.after
        let other = try AssistantIdentity(id: r.base.work.identity.id, generation: "different", key: nil)
        let row = try ComputerDirectory.Entry(identity: other, character: .ginger, name: "Work", state: .off)
        changed.operations.directory = try ComputerDirectory(computer: r.request.directory.computer, revision: 18,
            name: "Desktop", reason: nil, entries: r.request.directory.entries + [row])
        XCTAssertFalse(try r.observe(&progress, changed, ids: ids))
        changed = r.base.after
        changed.operations.enrolling = r.base.work.identity
        XCTAssertFalse(try r.observe(&progress, changed, ids: ids))
        XCTAssertFalse(progress.confirms(r.base.after))
    }
}

// Only values enter these controls. The joined monitor gets its wraps,
// observations and journal from the socket and the host.
private struct ResendReadings {
    let readings: RecoveryReadings
    var traffic: RecoveryProgress.Traffic
    var progress: RecoveryProgress

    init(_ mode: RecoveryProgress.Traffic.Mode = .resend) throws {
        let r = try RecoveryReadings()
        readings = r
        traffic = RecoveryProgress.Traffic(mode)
        progress = RecoveryProgress(r.request)
        for index in 1...6 {
            guard traffic.sent("initial-\(index)", progress: nil) else { throw TestFailure.injected }
        }
        guard progress.admit(.submit(r.request.operation), using: r.request.access, in: r.request.before),
              try r.observe(&progress, r.base.pending, ids: [r.first], queued: true),
              traffic.sent("first", progress: progress) else { throw TestFailure.injected }
    }

    func answer(_ word: String, id: String? = nil, sequence: Int64 = 1, generation: Int64 = 3,
                extra: [LinkJSON.Member] = []) throws -> LinkEnvelope {
        let message = try ControlMessage(.ack, [
            .init("mid", .string(id ?? readings.first)), .init("seq", .integer(sequence)),
            .init("gen", .integer(generation)), .init("state", .string(word))
        ] + extra)
        return LinkEnvelope(body: .control(message), sentAt: LinkTime(milliseconds: 21))
    }

    mutating func receive(_ frame: LinkEnvelope, stored: Bool = true) -> Bool {
        traffic.receive(frame, stored: stored, progress: &progress)
    }

    mutating func interrupt() throws {
        let r = readings
        guard traffic.sent("resend", progress: progress), try receive(answer("in_progress")),
              try receive(answer("uncertain")), try r.observe(&progress, r.held, ids: [r.first]),
              traffic.held, progress.held(r.held) else { throw TestFailure.injected }
    }

    mutating func lookup() throws {
        let r = readings
        guard progress.admit(.retry(operationID: r.request.operation.operationID), using: r.request.access, in: r.held),
              try r.observe(&progress, r.base.pending, ids: [r.first, r.second], queued: true),
              traffic.sent("lookup", progress: progress) else { throw TestFailure.injected }
    }
}

extension ComputerLoopbackTests {
    func testResendOfflineExactExchangeInEitherLookupAckOrder() throws {
        for ackFirst in [false, true] {
            var trace = try ResendReadings()
            let r = trace.readings
            let ids = [r.first, r.second]
            try trace.interrupt()
            XCTAssertEqual(trace.traffic.durableSends, 8)
            XCTAssertFalse(trace.progress.admit(.submit(r.request.operation), using: r.request.access, in: r.held))
            try trace.lookup()
            XCTAssertEqual(trace.traffic.durableSends, 9)
            let ack = LinkEnvelope(body: .control(try r.ack(r.second, 2)), sentAt: LinkTime(milliseconds: 22))
            let reply = LinkEnvelope(body: .control(try r.reply(r.second)), sentAt: LinkTime(milliseconds: 22),
                                     messageID: "receipt", number: 1)
            if ackFirst {
                XCTAssertTrue(trace.receive(ack))
                XCTAssertTrue(try r.observe(&trace.progress, r.held, ids: ids))
                XCTAssertFalse(trace.progress.held(r.held))
            }
            XCTAssertTrue(trace.receive(reply))
            XCTAssertTrue(try r.observe(&trace.progress, r.base.receipt, ids: ids, queued: !ackFirst))
            if !ackFirst {
                XCTAssertTrue(trace.receive(ack))
                XCTAssertTrue(try r.observe(&trace.progress, r.base.receipt, ids: ids))
            }
            XCTAssertFalse(trace.receive(ack))
            XCTAssertFalse(trace.receive(reply))
            XCTAssertFalse(trace.progress.admit(.retry(operationID: r.request.operation.operationID),
                                                using: r.request.access, in: r.held))
            XCTAssertTrue(try r.observe(&trace.progress, r.base.asking, ids: ids))
            for index in 1...3 {
                XCTAssertFalse(trace.traffic.complete)
                XCTAssertTrue(trace.traffic.sent("fresh-\(index)", progress: trace.progress))
            }
            XCTAssertFalse(trace.progress.confirms(r.base.asking))
            XCTAssertTrue(try r.observe(&trace.progress, r.base.after, ids: ids))
            XCTAssertTrue(trace.progress.confirms(r.base.after) && trace.traffic.complete)
            XCTAssertEqual(trace.traffic.durableSends, 12)
            XCTAssertFalse(trace.traffic.sent("extra", progress: trace.progress))
        }
    }

    func testResendOfflineMissingResendOrProgressCannotRetire() throws {
        var trace = try ResendReadings()
        let r = trace.readings
        let progress = try trace.answer("in_progress")
        let retirement = try trace.answer("uncertain")
        XCTAssertFalse(trace.receive(progress))
        XCTAssertFalse(trace.receive(retirement))
        XCTAssertFalse(try r.observe(&trace.progress, r.held, ids: [r.first]))
        XCTAssertTrue(trace.traffic.sent("resend", progress: trace.progress))
        XCTAssertFalse(trace.receive(retirement))
        XCTAssertFalse(trace.traffic.held)
        XCTAssertTrue(trace.receive(progress))
        XCTAssertTrue(trace.progress.firstPending)
        XCTAssertTrue(try r.observe(&trace.progress, r.base.pending, ids: [r.first], queued: true))
        XCTAssertFalse(try r.observe(&trace.progress, r.held, ids: [r.first]))
        XCTAssertFalse(trace.progress.admit(.retry(operationID: r.request.operation.operationID),
                                            using: r.request.access, in: r.held))
        XCTAssertFalse(trace.progress.held(r.held) || trace.traffic.held)
    }

    func testResendOfflineRejectsRepeatedWrapExtraSendsAndLateProgress() throws {
        var trace = try ResendReadings()
        let r = trace.readings
        let progress = try trace.answer("in_progress")
        XCTAssertFalse(trace.traffic.sent("first", progress: trace.progress))
        XCTAssertTrue(trace.traffic.sent("resend", progress: trace.progress))
        XCTAssertFalse(trace.traffic.sent("third", progress: trace.progress))
        XCTAssertTrue(trace.receive(progress))
        XCTAssertFalse(trace.receive(progress))
        XCTAssertFalse(trace.traffic.sent("again", progress: trace.progress))
        XCTAssertTrue(try trace.receive(trace.answer("uncertain")))
        XCTAssertFalse(trace.receive(progress))
        XCTAssertFalse(try trace.receive(trace.answer("uncertain")))
        XCTAssertTrue(try r.observe(&trace.progress, r.held, ids: [r.first]))
        XCTAssertFalse(trace.traffic.sent("late", progress: trace.progress))
        try trace.lookup()
        XCTAssertFalse(trace.receive(progress))
        XCTAssertFalse(try trace.receive(trace.answer("in_progress", id: r.second, sequence: 2)))
        XCTAssertFalse(trace.traffic.sent("early-read", progress: trace.progress))
    }

    func testResendOfflineRequiresExactDurableProgressAndUncertain() throws {
        var trace = try ResendReadings()
        let r = trace.readings
        XCTAssertTrue(trace.traffic.sent("resend", progress: trace.progress))
        for word in ["in_progress", "uncertain"] {
            let valid = try trace.answer(word)
            XCTAssertFalse(trace.receive(valid, stored: false))
            for wrong in try [trace.answer(word, id: r.second), trace.answer(word, sequence: 2),
                              trace.answer(word, generation: 4), trace.answer(word, extra: [.init("ok", .bool(true))]),
                              trace.answer(word, extra: [.init("code", .string("applied"))]),
                              trace.answer("not_saved"), trace.answer("accepted"), trace.answer("result")] {
                XCTAssertFalse(trace.receive(wrong))
            }
            var wrong = valid
            wrong.number = 1
            wrong.messageID = "numbered"
            XCTAssertFalse(trace.receive(wrong))
            wrong.number = nil
            XCTAssertFalse(trace.receive(wrong))
            wrong = valid
            wrong.acknowledges = 0
            XCTAssertFalse(trace.receive(wrong))
            wrong = valid
            wrong.generation = 3
            XCTAssertFalse(trace.receive(wrong))
            XCTAssertTrue(trace.receive(valid))
        }
        XCTAssertTrue(trace.traffic.held)
        XCTAssertFalse(trace.progress.held(r.held))
        XCTAssertFalse(try r.observe(&trace.progress, r.held, ids: [r.first]) { $0.attempts.append(r.first) })
        XCTAssertTrue(try r.observe(&trace.progress, r.held, ids: [r.first]))
        XCTAssertTrue(trace.progress.held(r.held))
    }

    func testResendOfflineRequiresSameQueuedItemUntilRetirement() throws {
        var trace = try ResendReadings()
        let r = trace.readings
        func file(_ id: String, have: Int64 = 0, session: Int64 = 1) throws -> [UInt8] {
            let content = try r.request.operation.request(id: id, pairing: 5).encoded()
            let item = LinkJSON.object([.init("seq", .integer(1)), .init("gen", .integer(3)),
                .init("mid", .string(id)), .init("kind", .integer(Int64(LinkEnvelope.controlKind))),
                .init("content", .string(content))])
            let document = LinkJSON.object([.init("v", .integer(1)), .init("paired", .bool(true)),
                .init("assistant", .string(r.request.access.assistant)), .init("pairing", .integer(5)),
                .init("session", .integer(session)), .init("gen", .integer(3)), .init("have", .integer(have)),
                .init("next", .integer(2)), .init("erase", .array([])), .init("items", .array([item]))])
            return Array(document.encoded().utf8)
        }
        let first = try file(r.first)
        XCTAssertTrue(trace.progress.stillQueued(first))
        XCTAssertTrue(trace.traffic.sent("resend", progress: trace.progress))
        XCTAssertTrue(try trace.receive(trace.answer("in_progress")))
        XCTAssertTrue(trace.progress.stillQueued(first))
        XCTAssertFalse(try trace.progress.stillQueued(file(r.second)))
        XCTAssertFalse(try trace.progress.stillQueued(file(r.first, have: 1)))
        XCTAssertFalse(try trace.progress.stillQueued(file(r.first, session: 2)))
        XCTAssertFalse(try r.observe(&trace.progress, r.base.pending, ids: [r.first], queued: true) {
            $0.attempts = [r.second]
        })
        XCTAssertTrue(try trace.receive(trace.answer("uncertain")))
        XCTAssertFalse(trace.progress.stillQueued(first))
    }

    func testResendOfflineNoLookupOrThirdSubmission() throws {
        var trace = try ResendReadings()
        let r = trace.readings
        let retry = AssistantDesk.Intent.retry(operationID: r.request.operation.operationID)
        try trace.interrupt()
        for id in [r.first, r.second] {
            let reply = LinkEnvelope(body: .control(try r.reply(id)), sentAt: LinkTime(milliseconds: 22),
                                     messageID: "receipt", number: 1)
            XCTAssertFalse(trace.receive(reply))
        }
        XCTAssertFalse(try r.observe(&trace.progress, r.base.pending, ids: [r.first, r.second], queued: true))
        XCTAssertFalse(trace.traffic.complete || trace.progress.confirms(r.base.after))
        try trace.lookup()
        XCTAssertFalse(try trace.receive(trace.answer("uncertain", id: r.second, sequence: 2)))
        XCTAssertFalse(try trace.receive(trace.answer("result", id: r.second, sequence: 2)))
        let ack = LinkEnvelope(body: .control(try r.ack(r.second, 2)), sentAt: LinkTime(milliseconds: 23))
        XCTAssertTrue(trace.receive(ack))
        XCTAssertTrue(try r.observe(&trace.progress, r.held, ids: [r.first, r.second]))
        XCTAssertFalse(trace.progress.admit(retry, using: r.request.access, in: r.held))
        XCTAssertFalse(trace.traffic.sent("third", progress: trace.progress))
        XCTAssertFalse(trace.traffic.complete || trace.progress.confirms(r.base.after))
    }

    func testResendOfflineOriginalRejectsResendAndProgress() throws {
        var trace = try ResendReadings(.original)
        let r = trace.readings
        XCTAssertEqual(trace.traffic.durableSends, 7)
        XCTAssertFalse(trace.traffic.sent("resend", progress: trace.progress))
        XCTAssertFalse(try trace.receive(trace.answer("in_progress")))
        XCTAssertTrue(try trace.receive(trace.answer("uncertain")))
        XCTAssertTrue(try r.observe(&trace.progress, r.held, ids: [r.first]))
        XCTAssertTrue(trace.traffic.held && trace.progress.held(r.held))
        try trace.lookup()
        XCTAssertEqual(trace.traffic.durableSends, 8)
        XCTAssertFalse(trace.traffic.sent("extra", progress: trace.progress))
        let ids = [r.first, r.second]
        let ack = LinkEnvelope(body: .control(try r.ack(r.second, 2)), sentAt: LinkTime(milliseconds: 22))
        XCTAssertTrue(trace.receive(ack))
        XCTAssertTrue(try r.observe(&trace.progress, r.held, ids: ids))
        let reply = LinkEnvelope(body: .control(try r.reply(r.second)), sentAt: LinkTime(milliseconds: 23),
                                 messageID: "receipt", number: 1)
        XCTAssertTrue(trace.receive(reply))
        XCTAssertTrue(try r.observe(&trace.progress, r.base.asking, ids: ids))
        for index in 1...3 { XCTAssertTrue(trace.traffic.sent("fresh-\(index)", progress: trace.progress)) }
        XCTAssertEqual(trace.traffic.durableSends, 11)
        XCTAssertTrue(try r.observe(&trace.progress, r.base.after, ids: ids))
        XCTAssertTrue(trace.traffic.complete && trace.progress.confirms(r.base.after))
        XCTAssertFalse(trace.traffic.sent("extra", progress: trace.progress))
    }
}

// The direct repeat has no retirement or lookup. Keep its evidence
// separate from both recovery modes. Only fixed categories leave the monitor.
private enum EarlyFailure: String, Error {
    case connection, transport, bootstrap, discovery, submission, publication
    case queueOwner, queueSession, queuePosition, queueItem, journal
    case repeatSend, progress, decision, refresh, incomplete
}

private struct EarlyRound {
    private(set) var ids = Set<String>()
    private(set) var state: RemoteState?
    private(set) var directory: ComputerDirectory?
    private(set) var picker: PickerSnapshot?

    mutating func take(_ message: ControlMessage, main: LinkPublicKey, excluding: Set<String>) throws {
        guard message.type == .state, let id = message.requestID, !ids.contains(id), !excluding.contains(id),
              !message.has("grant"), !message.carriesSecret else { throw EarlyFailure.discovery }
        if id.hasPrefix("ad.") {
            guard let uuid = UUID(uuidString: String(id.dropFirst(3))), id == "ad." + uuid.uuidString else {
                throw EarlyFailure.discovery
            }
            let rows = try AssistantDiscovery.directory(in: message, for: AssistantDiscovery.directoryRequest(id: id), main: main)
            let choice = try AssistantDiscovery.snapshot(in: message, for: AssistantDiscovery.pickerRequest(id: id),
                                                         assistant: main, computerKey: main)
            switch (rows, choice) {
            case (let rows?, nil) where directory == nil: directory = rows
            case (nil, let choice?) where picker == nil: picker = choice
            default: throw EarlyFailure.discovery
            }
        } else {
            guard state == nil, LinkHex.decode(id)?.count == 8,
                  let read = RemoteState.read(message), read.status?.working != nil else { throw EarlyFailure.discovery }
            state = read
        }
        ids.insert(id)
    }

    func matches(_ report: RemoteDesk.Report) -> Bool {
        ids.count == 3 && state == report.state && directory == report.operations.directory &&
            picker?.json == report.operations.picker?.json
    }
}

private struct EarlyExchange {
    let main: LinkPublicKey
    let relay: String
    let opened: Int64
    private(set) var sends = 0
    private(set) var received = 0
    private var wraps = Set<String>()
    private var echo: String?
    private var initial = EarlyRound()
    private var fresh = EarlyRound()
    private var reading: WaitingProgress?
    private var sessions = 0
    private var submitted = false
    private var attempt: String?
    private var issued: Int64?
    private var repeatedAt: Int64?
    private var refreshAt: Int64?
    private var progressAt: Int64?
    private var resultAt: Int64?
    private var acknowledged = false
    private var result: AssistantOperationResult?
    private var drained = false
    var request: WaitingRequest? { reading?.request }

    init(main: LinkPublicKey, relay: String, opened: Int64) {
        self.main = main
        self.relay = relay
        self.opened = opened
    }

    mutating func arm(_ request: WaitingRequest, device: String, sessions: Int, bytes: [UInt8]) throws {
        guard reading == nil, sends == 6, received == 6, initial.matches(request.before),
              request.directory.computer == main, request.access.owner.pairing == 1,
              request.read.scope.device == device, request.read.scope.wipe == 0,
              !initial.ids.contains("ad." + request.operation.operationID) else { throw EarlyFailure.discovery }
        self.sessions = sessions
        reading = WaitingProgress(request)
        try checkFile(bytes, stored: 0, queued: false)
    }

    mutating func admit(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access,
                        in report: RemoteDesk.Report) throws {
        guard !submitted, let request, request.accepts(intent, using: access, in: report) else {
            throw EarlyFailure.submission
        }
        submitted = true
    }

    // PhoneLink stores the issue time and the shared tags once. Each
    // transmission adds its own wrap around this exact numbered item.
    private func checkFile(_ bytes: [UInt8], stored: Int64, queued: Bool) throws {
        guard let request, let file = try? LinkJSON.parse(bytes: bytes, maximumBytes: 65_535), file.members?.count == 12,
              file.member("v") == .integer(1), file.member("paired") == .bool(true),
              file.member("assistant") == .string(main.hex), file.member("name") == .string("First"),
              file.member("relays") == .array([.string(relay)]), file.member("erase") == .array([]),
              file.member("pairing") == .integer(1), file.member("gen") == .integer(0)
        else { throw EarlyFailure.queueOwner }
        guard file.member("session") == .integer(1) else { throw EarlyFailure.queueSession }
        guard file.member("next") == .integer(attempt == nil ? 1 : 2), file.member("have") == .integer(stored),
              let items = file.member("items")?.arrayValue, items.count == (queued ? 1 : 0)
        else { throw EarlyFailure.queuePosition }
        guard let item = items.first else { return }
        guard let attempt, let issued, item.members?.count == 7, item.member("mid") == .string(attempt),
              item.member("at") == .integer(issued), item.member("tags") == .array([
                .array([.string("bl"), .string(LinkEnvelope.version)]), .array([.string("mid"), .string(attempt)]),
                .array([.string("gen"), .string("0")]), .array([.string("ts"), .string(String(issued))])
              ]), WaitingRequest.queued(bytes, operation: request.operation, owner: request.access.owner)
        else { throw EarlyFailure.queueItem }
    }

    private func checkJournal(_ journal: AssistantJournal, report: RemoteDesk.Report) throws {
        guard let request else { throw EarlyFailure.journal }
        var expected = AssistantJournal(owner: request.access.owner)
        try expected.observe(request.directory)
        if let receipt = report.operations.receipt {
            guard receipt == result else { throw EarlyFailure.decision }
            expected.receipt = receipt
            expected.advance(to: receipt.revision)
            if let directory = report.operations.directory { try expected.observe(directory) }
        } else if let attempt {
            expected.pending = request.operation
            expected.attempts = [attempt]
        }
        guard journal == expected, journal.pending?.json == expected.pending?.json else { throw EarlyFailure.journal }
    }

    mutating func publish(_ state: PhoneHost.Snapshot, bytes: [UInt8], journal: AssistantJournal, now: Int64) throws {
        guard var current = reading else { throw EarlyFailure.publication }
        let request = current.request
        let report = state.remote
        let scope = request.read.scope
        guard state.sessions == sessions, state.phase == .paired, state.scope == scope, state.reconciled,
              state.device == scope.device, state.assistant == main.hex, state.assistantName == "First",
              !state.opening, !state.indeterminate, !state.mustErase, state.chatLoaded, state.known.isEmpty,
              state.removedWhilePairing == nil, state.unsettledDeletions.isEmpty, state.filesReceiving.isEmpty,
              state.filesSettled == 0, state.filesUnsaved.isEmpty, state.custodyRefusals == 0,
              state.relaysUp == 1, state.relaysAdopted == 0, state.relays.count == 1, let line = state.relays.first,
              line.address == relay, line.up, line.connects == 1, line.failures == 0, line.refused == 0,
              state.counted.keys.allSatisfy({ $0 == "presenceSaid" }), (0...1).contains(state.unanswered),
              state.storedThrough == (report.operations.receipt == nil ? 0 : 1)
        else { throw EarlyFailure.publication }

        let queued = state.unanswered == 1
        if queued && attempt == nil {
            guard submitted, sends == 6, report.operations.pending?.json == request.operation.json,
                  journal.attempts.count == 1, let id = journal.attempts.first,
                  !initial.ids.contains("ad." + String(id.dropFirst(3))),
                  let file = try? LinkJSON.parse(bytes: bytes, maximumBytes: 65_535),
                  let at = file.member("items")?.arrayValue?.first?.member("at")?.integerValue,
                  at >= request.read.since, at <= now else { throw EarlyFailure.submission }
            attempt = id
            issued = at
        }
        try checkFile(bytes, stored: state.storedThrough, queued: queued)
        try checkJournal(journal, report: report)
        if report.operations.receipt != nil {
            guard let resultAt, resultAt <= now,
                  report.operations.directory == nil || report.operations.directory == fresh.directory,
                  report.operations.picker == nil || report.operations.picker?.json == fresh.picker?.json
            else { throw EarlyFailure.refresh }
            if report.state != request.before.state {
                guard report.state == fresh.state, let asked = report.stateAskedAt, asked >= resultAt,
                      let receivedAt = report.stateAt, receivedAt <= now else { throw EarlyFailure.refresh }
            }
        }
        if attempt == nil {
            guard report == request.before else { throw EarlyFailure.publication }
        } else {
            guard !queued || !drained, queued || acknowledged,
                  report.operations.retryable == (!queued && report.operations.receipt == nil),
                  report == current.last || current.observe(report, stored: state.storedThrough, unanswered: state.unanswered)
            else { throw EarlyFailure.publication }
            if !queued { drained = true }
        }
        reading = current
    }

    private func held(_ bytes: [UInt8]?) throws {
        guard submitted, attempt != nil, !drained, let reading, let bytes,
              reading.last.operations.pending?.json == reading.request.operation.json,
              !reading.last.operations.retryable, reading.last.operations.receipt == nil else {
            throw EarlyFailure.repeatSend
        }
        try checkFile(bytes, stored: 0, queued: true)
    }

    // Count the two directions separately. The peer authenticates the
    // phone's ciphertext and proves the writer is still pre-activation.
    mutating func sent(_ wrap: String, at: Int64, bytes: [UInt8]?, journal: AssistantJournal?) throws {
        guard !wraps.contains(wrap) else { throw EarlyFailure.repeatSend }
        switch sends + 1 {
        case 1...3:
            guard received == sends else { throw EarlyFailure.bootstrap }
        case 4...6:
            guard received >= 2, request == nil else { throw EarlyFailure.discovery }
        case 7, 8:
            guard received == 6, let issued, at >= issued, let journal, let reading else { throw EarlyFailure.repeatSend }
            try held(bytes)
            try checkJournal(journal, report: reading.last)
            if sends == 7 { repeatedAt = at }
        case 9...11:
            guard let result, let resultAt, at >= resultAt, let reading, reading.last.operations.receipt == result,
                  let bytes, let journal
            else { throw EarlyFailure.refresh }
            try checkFile(bytes, stored: 1, queued: !drained)
            try checkJournal(journal, report: reading.last)
            if sends == 8 { refreshAt = at }
        default: throw EarlyFailure.repeatSend
        }
        wraps.insert(wrap)
        sends += 1
    }

    mutating func receive(_ frame: LinkEnvelope, stored: Bool, signer: LinkPublicKey, device: String,
                          now: Int64, bytes: [UInt8]?) throws {
        let at = frame.sentAt.milliseconds
        guard signer == main, stored, at >= opened, at <= now, frame.generation == nil, frame.acknowledges == nil,
              frame.role == nil, frame.originDevice == nil, frame.part == nil, frame.attachedTo == nil,
              frame.fileName == nil, frame.fileClass == nil, (frame.number == nil) == (frame.messageID == nil),
              case .control(let message) = frame.body, !message.has("grant"), !message.carriesSecret,
              message.transport(sentBy: .assistant) == (frame.number == nil ? .durable : .numbered)
        else { throw EarlyFailure.transport }
        if let request, device != request.read.scope.device { throw EarlyFailure.connection }

        switch received + 1 {
        case 1:
            guard sends == 1, message.type == .pairOK, message.number("pairing") == 1,
                  message.number("wipe") == 0 else { throw EarlyFailure.bootstrap }
        case 2:
            guard sends == 2, message.type == .hello, let nonce = message.text("echo"),
                  message.number("pairing") == 1,
                  ["wipe", "floor", "cutoff", "high", "accepted"].allSatisfy({ message.number($0) == 0 })
            else { throw EarlyFailure.bootstrap }
            echo = nonce
        case 3:
            guard sends >= 3, message.type == .reconcile, message.text("echo") == echo,
                  message.number("have") == 0, message.number("wipe") == 0 else { throw EarlyFailure.bootstrap }
            echo = nil
        case 4...6:
            guard sends > received else { throw EarlyFailure.discovery }
            try initial.take(message, main: main, excluding: [])
        case 7...9:
            guard sends >= 8, let attempt, let repeatedAt, at >= repeatedAt, let request else { throw EarlyFailure.progress }
            if received <= 7 { try held(bytes) }
            if received == 6 {
                guard sends == 8, try message == Self.ack(attempt, final: false),
                      LinkCall.answer(itemID: attempt, number: 1, word: "in_progress", code: nil) == .other
                else { throw EarlyFailure.progress }
                progressAt = at
            } else {
                guard let progressAt, at >= progressAt else { throw EarlyFailure.decision }
                if message.type == .ack {
                    guard !acknowledged, try message == Self.ack(attempt, final: true),
                          LinkCall.answer(itemID: attempt, number: 1, word: "result", code: message.text("code")) ==
                            .answer(itemID: attempt, number: 1, state: .accepted, code: nil)
                    else { throw EarlyFailure.decision }
                    acknowledged = true
                } else {
                    let command = try request.operation.request(id: attempt, pairing: request.access.owner.pairing)
                    guard result == nil, frame.number == 1, let mid = frame.messageID, LinkHex.decode(mid)?.count == 8,
                          let reply = try? AssistantOperationResult(reply: message, for: command, assistant: main,
                                                                    pairing: request.access.owner.pairing),
                          request.applied(reply), try message == reply.reply(to: command)
                    else { throw EarlyFailure.decision }
                    result = reply
                    resultAt = at
                }
            }
        case 10...12:
            guard sends >= received, acknowledged, let result, let refreshAt, let request, let attempt,
                  reading?.last.operations.receipt == result, at >= refreshAt
            else { throw EarlyFailure.refresh }
            let reserved = initial.ids.union(["ad." + request.operation.operationID, "ad." + String(attempt.dropFirst(3))])
            try fresh.take(message, main: main, excluding: reserved)
            if let directory = fresh.directory, !request.rediscovered(directory, result: result) {
                throw EarlyFailure.refresh
            }
            if let picker = fresh.picker, picker.json != request.before.operations.picker?.json {
                throw EarlyFailure.refresh
            }
            if let state = fresh.state, state.status?.working != request.before.state?.status?.working {
                throw EarlyFailure.refresh
            }
        default: throw EarlyFailure.transport
        }
        received += 1
    }

    private static func ack(_ id: String, final: Bool) throws -> ControlMessage {
        var fields: [LinkJSON.Member] = [
            .init("mid", .string(id)), .init("gen", .integer(0)), .init("seq", .integer(1)),
            .init("state", .string(final ? "result" : "in_progress"))
        ]
        if final { fields += [.init("ok", .bool(true)), .init("code", .string("applied"))] }
        return try ControlMessage(.ack, fields)
    }

    func confirmed(_ report: RemoteDesk.Report) -> Bool {
        sends == 11 && received == 12 && submitted && attempt != nil && progressAt != nil && acknowledged &&
            drained && result != nil && result == report.operations.receipt && fresh.matches(report) &&
            reading?.confirms(report) == true
    }

    func finish(bytes: [UInt8], journal: AssistantJournal) throws {
        guard let reading, confirmed(reading.last) else { throw EarlyFailure.incomplete }
        try checkFile(bytes, stored: 1, queued: false)
        try checkJournal(journal, report: reading.last)
    }
}

private protocol LoopbackMonitor: Sendable {
    func firstConnection() -> Bool
    func sent(_ text: String)
    func inspect(_ event: SocketEvent, keys: MemoryKeyStore)
    func published(_ update: PhoneHost.Update)
    var failed: Bool { get }
}

/// Observe real Link traffic without delaying delivery for an expected
/// event. SQLite is read only on the host's synchronous callbacks, never
/// from the socket reader. Preserve the first failure through teardown.
private final class EarlyMonitor: LoopbackMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private let chat: SQLiteChatStore
    private let disk: MemoryDisk
    private var exchange: EarlyExchange
    private var intake = LinkIntake()
    private var failure: EarlyFailure?
    private var connected = false
    private var device: String?
    private var subscribed = false
    private var caughtUp = false
    private var pending = Set<String>()
    private var durable = Set<String>()
    private var deletable = Set<String>()
    private var active = false
    private var cumulative = false
    private var background = false
    private var finished = false
    private var ended = false

    init(_ offer: LoopbackOffer, chat: SQLiteChatStore, disk: MemoryDisk) {
        self.chat = chat
        self.disk = disk
        exchange = EarlyExchange(main: offer.main, relay: offer.relay.canonical, opened: SystemLinkClock().now().milliseconds)
    }

    var failed: Bool { lock.withLock { failure != nil } }
    var status: String { lock.withLock { (failure ?? .incomplete).rawValue } }
    var complete: Bool { lock.withLock { failure == nil && finished && ended } }

    @discardableResult
    private func check(_ body: () throws -> Void) -> Bool {
        lock.withLock {
            guard failure == nil else { return false }
            do {
                guard !ended else { throw EarlyFailure.connection }
                try body()
                return true
            } catch {
                failure = error as? EarlyFailure ?? .transport
                return false
            }
        }
    }

    func firstConnection() -> Bool {
        check {
            guard !connected else { throw EarlyFailure.connection }
            connected = true
        }
    }

    func sent(_ text: String) {
        check {
            guard let device else { throw EarlyFailure.connection }
            let frame = try ClientFrame(frame: Array(text.utf8))
            if !subscribed {
                let filter = RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [device])
                guard frame == .request(subscription: RelayHub.subscription, filters: [filter]) else {
                    throw EarlyFailure.connection
                }
                subscribed = true
                return
            }
            guard case .publish(let event) = frame, pending.insert(event.id).inserted,
                  (try? event.verify()) != nil else { throw EarlyFailure.transport }
            if event.kind == Deletion.kind {
                let ids = event.tagValues("e")
                guard event.pubkey == device, event.content.isEmpty, !ids.isEmpty,
                      event.tags == ids.map({ ["e", $0] }) + [["k", String(GiftWrap.durableKind)]],
                      ids.allSatisfy({ deletable.remove($0) != nil }) else { throw EarlyFailure.transport }
                return
            }
            let recipient = ["p", exchange.main.hex]
            if event.kind == GiftWrap.ephemeralKind {
                guard event.tags == [recipient] else { throw EarlyFailure.transport }
                switch exchange.received {
                case 2...6 where !active && exchange.sends <= 6: active = true
                case 8...9 where !cumulative && LinkFileProbe.read(disk.load(.app))?.have == 1: cumulative = true
                case 12 where finished && !background && cumulative: background = true
                default: throw EarlyFailure.transport
                }
                return
            }
            guard event.kind == GiftWrap.durableKind, let expiry = try Expiration.value(in: event.tags),
                  expiry > SystemLinkClock().now().seconds, event.tags == [recipient, Expiration.tag(at: expiry)]
            else { throw EarlyFailure.transport }
            // A relay ticket still waiting for acceptance could produce
            // another wrap independently of PhoneLink's automatic retry.
            if exchange.sends == 7, !durable.isEmpty { throw EarlyFailure.repeatSend }
            let saved = try exchange.request.map { try chat.assistantJournal($0.access.owner) }
            try exchange.sent(event.id, at: SystemLinkClock().now().milliseconds, bytes: disk.bytes(.app), journal: saved)
            durable.insert(event.id)
        }
    }

    func inspect(_ event: SocketEvent, keys: MemoryKeyStore) {
        check {
            guard connected, let key = keys.current else { throw EarlyFailure.connection }
            if case .opened = event {
                guard device == nil else { throw EarlyFailure.connection }
                device = key.publicKey.hex
                return
            }
            guard let device, key.publicKey.hex == device, subscribed else { throw EarlyFailure.connection }
            if case .pong = event { return }
            guard case .text(let bytes) = event else { throw EarlyFailure.connection }
            switch try RelayFrame(frame: bytes) {
            case .endOfStored(let subscription):
                guard subscription == RelayHub.subscription, !caughtUp else { throw EarlyFailure.connection }
                caughtUp = true
            case .ok(let id, let accepted, _):
                guard accepted, pending.remove(id) != nil else { throw EarlyFailure.transport }
                durable.remove(id)
            case .event(let subscription, let wrap):
                let now = SystemLinkClock().now()
                let main = exchange.main
                guard subscription == RelayHub.subscription,
                      case .opened(let input) = intake.take(wrap, recipient: key, now: now, admits: { $0 == main }),
                      deletable.insert(input.wrapID).inserted else { throw EarlyFailure.transport }
                try exchange.receive(input.envelope, stored: input.stored, signer: input.signer, device: device,
                                     now: now.milliseconds, bytes: disk.bytes(.app))
            default: throw EarlyFailure.transport
            }
        }
    }

    func arm(_ request: WaitingRequest, sessions: Int) -> Bool {
        check {
            guard caughtUp, let device, let bytes = disk.bytes(.app) else { throw EarlyFailure.connection }
            try exchange.arm(request, device: device, sessions: sessions, bytes: bytes)
        }
    }

    func admit(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access, in report: RemoteDesk.Report) -> Bool {
        check { try exchange.admit(intent, using: access, in: report) }
    }

    func published(_ update: PhoneHost.Update) {
        check {
            switch update {
            case .problem: throw EarlyFailure.publication
            case .ended:
                guard finished, let request = exchange.request, let bytes = disk.bytes(.app),
                      let saved = try? chat.assistantJournal(request.access.owner) else { throw EarlyFailure.incomplete }
                try exchange.finish(bytes: bytes, journal: saved)
                ended = true
            case .state(let state, let rows):
                guard rows?.rows.isEmpty != false else { throw EarlyFailure.publication }
                guard let request = exchange.request else { return }
                guard let bytes = disk.bytes(.app), let saved = try? chat.assistantJournal(request.access.owner)
                else { throw EarlyFailure.journal }
                try exchange.publish(state, bytes: bytes, journal: saved, now: SystemLinkClock().now().milliseconds)
                if finished && !exchange.confirmed(state.remote) { throw EarlyFailure.refresh }
            }
        }
    }

    func confirmed(_ report: RemoteDesk.Report) -> Bool {
        lock.withLock {
            guard failure == nil, cumulative, durable.isEmpty, exchange.confirmed(report) else { return false }
            finished = true
            return true
        }
    }
}

/// Fixed readings for the same monitor used by the socket and host.
private struct EarlyReadings {
    let base: WaitingReadings
    let request: WaitingRequest
    let pending: RemoteDesk.Report
    let receipt: RemoteDesk.Report
    let after: RemoteDesk.Report
    let first = "ao.12345678-0000-4000-8000-00000000000A"
    let other = "ao.12345678-0000-4000-8000-00000000000B"
    let relay = "ws://127.0.0.1:23456/"
    var main: LinkPublicKey { request.directory.computer }
    var asking: RemoteDesk.Report {
        var report = receipt
        report.asking = true
        return report
    }

    init() throws {
        let sample = try WaitingReadings()
        base = sample
        let scope = ChatScope(assistant: sample.request.access.assistant, device: "phone", wipe: 0)
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: 1)))
        desk.refresh()
        var report = sample.request.before
        report.scope = scope
        report.operations.access = desk.report.access
        report.state = RemoteState(id: "1111111111111111", version: 1, status: .init(working: false))
        request = try XCTUnwrap(WaitingRequest(main: sample.request.directory.computer, before: report,
                                               operation: sample.request.operation, since: 20))
        report.operations.pending = sample.request.operation
        pending = report
        desk.refresh()
        report.operations = desk.report
        report.operations.receipt = sample.result
        receipt = report
        report = sample.after
        report.scope = scope
        report.operations.access = desk.report.access
        report.state = RemoteState(id: "2222222222222222", version: 1, status: .init(working: false))
        report.stateAskedAt = 25
        report.stateAt = 31
        after = report
    }

    func file(queued: Bool = true, have: Int64 = 0, next: Int64 = 2, id: String? = nil, session: Int64 = 1,
              paired: Bool = true, wipe: Int64 = 0, pairing: Int64 = 1, at: Int64 = 21,
              number: Int64 = 1, content: String? = nil, tag: String? = nil) throws -> [UInt8] {
        let mid = id ?? first
        let command = try request.operation.request(id: mid, pairing: 1)
        let tags: [[String]] = [["bl", "1"], ["mid", tag ?? mid], ["gen", "0"], ["ts", String(at)]]
        let item = LinkJSON.object([
            .init("gen", .integer(0)), .init("seq", .integer(number)), .init("mid", .string(mid)),
            .init("kind", .integer(Int64(LinkEnvelope.controlKind))), .init("content", .string(content ?? command.encoded())),
            .init("tags", .array(tags.map { .array($0.map { .string($0) }) })), .init("at", .integer(at))
        ])
        let file = LinkJSON.object([
            .init("v", .integer(1)), .init("assistant", .string(main.hex)), .init("name", .string("First")),
            .init("relays", .array([.string(relay)])), .init("paired", .bool(paired)), .init("pairing", .integer(pairing)),
            .init("gen", .integer(wipe)), .init("have", .integer(have)), .init("next", .integer(next)),
            .init("session", .integer(session)), .init("erase", .array([])), .init("items", .array(queued ? [item] : []))
        ])
        return Array(file.encoded().utf8)
    }

    func journal(_ report: RemoteDesk.Report) throws -> AssistantJournal {
        var saved = AssistantJournal(owner: request.access.owner)
        try saved.observe(request.directory)
        if let result = report.operations.receipt {
            saved.receipt = result
            saved.advance(to: result.revision)
            if let directory = report.operations.directory { try saved.observe(directory) }
        } else if let operation = report.operations.pending {
            saved.pending = operation
            saved.attempts = [first]
        }
        return saved
    }

    func snapshot(_ report: RemoteDesk.Report, queued: Bool) -> PhoneHost.Snapshot {
        var state = PhoneHost.Snapshot()
        state.phase = .paired
        state.reconciled = true
        state.assistant = main.hex
        state.assistantName = "First"
        state.device = request.read.scope.device
        state.scope = request.read.scope
        state.chatLoaded = true
        state.relaysUp = 1
        state.relays = [.init(address: relay, up: true, accepted: 0, refused: 0, connects: 1, failures: 0)]
        state.remote = report
        state.unanswered = queued ? 1 : 0
        state.storedThrough = report.operations.receipt == nil ? 0 : 1
        return state
    }

    func publish(_ trace: inout EarlyExchange, _ report: RemoteDesk.Report, queued: Bool = false) throws {
        let state = snapshot(report, queued: queued)
        try trace.publish(state, bytes: file(queued: queued, have: state.storedThrough), journal: journal(report), now: 35)
    }

    func frames(_ report: RemoteDesk.Report, fresh: Bool) throws -> [LinkEnvelope] {
        let state = try XCTUnwrap(report.state)
        let directory = try XCTUnwrap(report.operations.directory)
        let picker = try XCTUnwrap(report.operations.picker)
        let prefix = "ad.12345678-0000-4000-8000-0000000000"
        func answer(_ id: String, _ section: String, _ data: LinkJSON) throws -> LinkEnvelope {
            let message = try ControlMessage(.state, [.init("id", .string(id)), .init("v", .integer(1)),
                .init("sections", .object([.init(section, data)]))])
            return LinkEnvelope(body: .control(message), sentAt: LinkTime(milliseconds: fresh ? 30 : 11))
        }
        return try [
            answer(state.id, "status", .object([.init("activity", .string("idle"))])),
            answer(prefix + (fresh ? "13" : "11"), "assistants", .object([.init("computer", directory.json)])),
            answer(prefix + (fresh ? "14" : "12"), "providers", .object([.init("picker", picker.json)]))
        ]
    }

    func answer(_ word: String = "in_progress", id: String? = nil, gen: Int64 = 0, seq: Int64 = 1,
                extra: [LinkJSON.Member] = []) throws -> LinkEnvelope {
        let message = try ControlMessage(.ack, [
            .init("mid", .string(id ?? first)), .init("state", .string(word)), .init("seq", .integer(seq)),
            .init("gen", .integer(gen))
        ] + extra)
        return LinkEnvelope(body: .control(message), sentAt: LinkTime(milliseconds: word == "in_progress" ? 22 : 23))
    }

    func ack(_ id: String? = nil) throws -> LinkEnvelope {
        try answer("result", id: id, extra: [.init("ok", .bool(true)), .init("code", .string("applied"))])
    }

    func reply(_ id: String? = nil, pairing: Int64 = 1, result: AssistantOperationResult? = nil) throws -> LinkEnvelope {
        let message = try (result ?? base.result).reply(to: request.operation.request(id: id ?? first, pairing: pairing))
        return LinkEnvelope(body: .control(message), sentAt: LinkTime(milliseconds: 23),
                            messageID: "abcdef0123456789", number: 1)
    }

    func receive(_ trace: inout EarlyExchange, _ frame: LinkEnvelope, stored: Bool = true,
                 device: String = "phone", bytes: [UInt8]? = nil) throws {
        try trace.receive(frame, stored: stored, signer: main, device: device, now: 35, bytes: bytes ?? file())
    }

    func initial() throws -> EarlyExchange {
        var trace = EarlyExchange(main: main, relay: relay, opened: 1)
        let echo = String(repeating: "1", count: 32)
        let messages = try [
            ControlMessage(.pairOK, [.init("pairing", .integer(1)), .init("wipe", .integer(0))]),
            ControlMessage(.hello, [.init("echo", .string(echo)), .init("n", .string(String(repeating: "2", count: 32))),
                .init("wipe", .integer(0)), .init("floor", .integer(0)), .init("cutoff", .integer(0)),
                .init("high", .integer(0)), .init("accepted", .integer(0)), .init("pairing", .integer(1))]),
            ControlMessage(.reconcile, [.init("echo", .string(echo)), .init("have", .integer(0)), .init("wipe", .integer(0))])
        ]
        for message in messages {
            try trace.sent(message.type.rawValue, at: 5, bytes: nil, journal: nil)
            try receive(&trace, LinkEnvelope(body: .control(message), sentAt: LinkTime(milliseconds: 5)))
        }
        for (index, frame) in try frames(request.before, fresh: false).enumerated() {
            try trace.sent("initial-\(index)", at: 10, bytes: nil, journal: nil)
            try receive(&trace, frame)
        }
        return trace
    }

    func armed() throws -> EarlyExchange {
        var trace = try initial()
        try trace.arm(request, device: "phone", sessions: 0, bytes: file(queued: false, next: 1))
        try trace.admit(.submit(request.operation), using: request.access, in: request.before)
        return trace
    }

    func sent(repeated: Bool = true, progress: Bool = true) throws -> EarlyExchange {
        var trace = try armed()
        try publish(&trace, pending, queued: true)
        try trace.sent("first", at: 21, bytes: file(), journal: journal(pending))
        if repeated {
            try trace.sent("repeat", at: 22, bytes: file(), journal: journal(pending))
            if progress { try receive(&trace, answer()) }
        }
        return trace
    }

    func decided(ackFirst: Bool) throws -> EarlyExchange {
        var trace = try sent()
        if ackFirst {
            try receive(&trace, ack())
            var held = pending
            held.operations.retryable = true
            try publish(&trace, held)
        }
        try receive(&trace, reply())
        try publish(&trace, receipt, queued: !ackFirst)
        if !ackFirst {
            try receive(&trace, ack(), bytes: file(have: 1))
            try publish(&trace, receipt)
        }
        try publish(&trace, asking)
        return trace
    }

    func refresh(_ trace: inout EarlyExchange) throws {
        for (index, frame) in try frames(after, fresh: true).enumerated() {
            try trace.sent("fresh-\(index)", at: 26, bytes: file(queued: false, have: 1), journal: journal(asking))
            try receive(&trace, frame)
        }
        try publish(&trace, after)
    }
}

extension ComputerLoopbackTests {
    func testEarlyOfflineDirectInEitherAckOrder() throws {
        let r = try EarlyReadings()
        for ackFirst in [false, true] {
            var trace = try r.decided(ackFirst: ackFirst)
            XCTAssertEqual(trace.sends, 8)
            XCTAssertEqual(trace.received, 9)
            XCTAssertFalse(trace.confirmed(r.asking))
            try r.refresh(&trace)
            XCTAssertEqual(trace.sends, 11)
            XCTAssertEqual(trace.received, 12)
            XCTAssertTrue(trace.confirmed(r.after))
            let saved = try r.journal(r.after)
            try trace.finish(bytes: r.file(queued: false, have: 1), journal: saved)
            XCTAssertThrowsError(try trace.finish(bytes: r.file(queued: false, have: 1, session: 2), journal: saved)) {
                XCTAssertTrue(($0 as? EarlyFailure) == .queueSession)
            }
            XCTAssertThrowsError(try trace.finish(bytes: r.file(queued: false, have: 1), journal: r.journal(r.pending)))
            XCTAssertThrowsError(try trace.sent("extra", at: 26, bytes: r.file(queued: false, have: 1), journal: r.journal(r.after)))
            XCTAssertThrowsError(try r.receive(&trace, r.reply()))
            XCTAssertThrowsError(try r.receive(&trace, r.ack()))
            XCTAssertThrowsError(try r.receive(&trace, r.answer()))
            XCTAssertThrowsError(try r.publish(&trace, r.pending, queued: true))
        }
    }

    func testEarlyOfflineConnectionAndFailureAreOneWay() throws {
        let offer = try XCTUnwrap(LoopbackOffer(sample([local]), now: now))
        let memory = try XCTUnwrap(URL(string: "%3Amemory%3A"))
        guard memory.path == ":memory:" else { return XCTFail("Memory store required") }
        let chat = SQLiteChatStore(url: memory, slot: .legacy, preparing: true)
        for fault in 0...3 {
            let monitor = EarlyMonitor(offer, chat: chat, disk: MemoryDisk())
            XCTAssertTrue(monitor.firstConnection())
            XCTAssertFalse(monitor.failed)
            switch fault {
            case 0: XCTAssertFalse(monitor.firstConnection())
            case 1: monitor.inspect(.opened, keys: MemoryKeyStore())
            case 2: monitor.sent("invalid")
            default: monitor.published(.ended)
            }
            XCTAssertTrue(monitor.failed)
            let first = monitor.status
            monitor.published(.problem("unavailable"))
            XCTAssertTrue(monitor.status == first)
            XCTAssertFalse(monitor.complete || monitor.firstConnection())
        }
    }

    func testEarlyOfflineRequiresPairingAndOneCurrentSubmit() throws {
        let r = try EarlyReadings()
        let op = r.request.operation
        let baseline = try r.file(queued: false, next: 1)
        var empty = EarlyExchange(main: r.main, relay: r.relay, opened: 1)
        XCTAssertThrowsError(try empty.arm(r.request, device: "phone", sessions: 0, bytes: baseline))
        XCTAssertThrowsError(try r.receive(&empty, r.answer()))
        var trace = try r.initial()
        XCTAssertThrowsError(try trace.arm(r.request, device: "other", sessions: 0, bytes: baseline))
        try trace.arm(r.request, device: "phone", sessions: 0, bytes: baseline)
        XCTAssertThrowsError(try trace.arm(r.request, device: "phone", sessions: 0, bytes: baseline))
        XCTAssertThrowsError(try r.publish(&trace, r.pending, queued: true))
        XCTAssertThrowsError(try trace.admit(.retry(operationID: op.operationID), using: r.request.access, in: r.request.before))
        XCTAssertThrowsError(try trace.admit(.refresh, using: r.request.access, in: r.request.before))
        XCTAssertThrowsError(try trace.admit(.submit(op), using: r.request.access, in: r.pending))
        let changed = try AssistantOperation(operationID: "12345678-0000-4000-8000-000000000003",
            computer: op.computer, target: op.target, revision: op.revision, action: op.action)
        XCTAssertThrowsError(try trace.admit(.submit(changed), using: r.request.access, in: r.request.before))
        try trace.admit(.submit(op), using: r.request.access, in: r.request.before)
        XCTAssertThrowsError(try trace.admit(.submit(op), using: r.request.access, in: r.request.before))
        XCTAssertThrowsError(try trace.sent("unpublished", at: 22, bytes: r.file(), journal: r.journal(r.pending)))
    }

    func testEarlyOfflineRequiresUniqueRepeatThenProgress() throws {
        let r = try EarlyReadings()
        var trace = try r.sent(repeated: false)
        let file = try r.file()
        let held = try r.journal(r.pending)
        XCTAssertThrowsError(try trace.sent("first", at: 21, bytes: file, journal: held))
        XCTAssertThrowsError(try trace.sent("initial-0", at: 22, bytes: file, journal: held))
        XCTAssertThrowsError(try r.receive(&trace, r.answer()))
        XCTAssertThrowsError(try r.receive(&trace, r.ack()))
        XCTAssertThrowsError(try r.receive(&trace, r.reply()))
        try trace.sent("repeat", at: 22, bytes: file, journal: held)
        XCTAssertThrowsError(try trace.sent("third", at: 22, bytes: file, journal: held))
        XCTAssertThrowsError(try r.receive(&trace, r.ack()))
        XCTAssertThrowsError(try r.receive(&trace, r.reply()))
        XCTAssertThrowsError(try r.publish(&trace, r.receipt))
        try r.receive(&trace, r.answer())
        try r.publish(&trace, r.pending, queued: true)
        XCTAssertThrowsError(try r.receive(&trace, r.answer()))
        XCTAssertThrowsError(try r.receive(&trace, r.answer("uncertain")))
        XCTAssertThrowsError(try trace.sent("late", at: 22, bytes: file, journal: held))
        XCTAssertFalse(trace.confirmed(r.after))
    }

    func testEarlyOfflineRepeatPinsQueueAndJournal() throws {
        let r = try EarlyReadings()
        let original = try r.sent(repeated: false)
        let journal = try r.journal(r.pending)
        for bytes in try [r.file(queued: false), r.file(have: 1), r.file(next: 3), r.file(id: r.other),
                          r.file(session: 2), r.file(paired: false), r.file(wipe: 1), r.file(pairing: 2),
                          r.file(at: 22), r.file(number: 2), r.file(content: "changed"), r.file(tag: r.other), []] {
            var trace = original
            XCTAssertThrowsError(try trace.sent("repeat", at: 22, bytes: bytes, journal: journal))
            try trace.sent("repeat", at: 22, bytes: r.file(), journal: journal)
            XCTAssertThrowsError(try r.receive(&trace, r.answer(), bytes: bytes))
            try r.receive(&trace, r.answer())
            XCTAssertThrowsError(try r.receive(&trace, r.reply(), bytes: bytes))
        }
        var trace = original
        XCTAssertThrowsError(try trace.sent("repeat", at: 22, bytes: nil, journal: journal))
        XCTAssertThrowsError(try trace.sent("repeat", at: 22, bytes: r.file(), journal: nil))
        for fault in 0...5 {
            var saved = journal
            switch fault {
            case 0: saved.attempts = [r.other]
            case 1: saved.attempts.append(r.first)
            case 2: saved.pending = nil
            case 3: saved.roster = nil
            case 4: saved.receipt = r.base.result
            default: saved = AssistantJournal(owner: .init(scope: r.request.read.scope, pairing: 2))
            }
            XCTAssertThrowsError(try trace.sent("repeat", at: 22, bytes: r.file(), journal: saved))
            XCTAssertThrowsError(try trace.publish(r.snapshot(r.pending, queued: true), bytes: r.file(), journal: saved, now: 22))
        }
    }

    func testEarlyOfflineRejectsChangedHostOrUnpairedPublication() throws {
        let r = try EarlyReadings()
        let original = try r.sent()
        let held = try r.journal(r.pending)
        for fault in 0...12 {
            var trace = original
            var state = r.snapshot(r.pending, queued: true)
            switch fault {
            case 0: state.sessions += 1
            case 1: state.device = "other"
            case 2: state.phase = .unpaired
            case 3: state.reconciled = false
            case 4: state.relays[0].connects += 1
            case 5: state.relays[0].address = "ws://127.0.0.1:23457/"
            case 6: state.scope?.wipe += 1
            case 7: state.remote.operations.access = r.after.operations.access
            case 8: state.counted["duplicate"] = 1
            case 9: state.custodyRefusals = 1
            case 10: state.remote.operations.enrolling = r.base.work.identity
            case 11: state.remote.operations.enrollmentResult = r.base.result
            default: state.unanswered = 2
            }
            XCTAssertThrowsError(try trace.publish(state, bytes: r.file(), journal: held, now: 22))
        }
        var trace = original
        var premature = r.pending
        premature.operations.retryable = true
        XCTAssertThrowsError(try r.publish(&trace, premature))
        try r.receive(&trace, r.ack())
        try r.publish(&trace, premature)
        XCTAssertThrowsError(try r.publish(&trace, r.pending, queued: true))
        XCTAssertThrowsError(try trace.admit(.retry(operationID: r.request.operation.operationID),
                                             using: r.request.access, in: premature))
    }

    func testEarlyOfflineOnlyExactAuthenticatedDurableAnswers() throws {
        let r = try EarlyReadings()
        let other = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        for (index, frame) in try [r.answer(), r.ack(), r.reply()].enumerated() {
            var trace = try r.sent(progress: index != 0)
            XCTAssertThrowsError(try r.receive(&trace, frame, stored: false))
            XCTAssertThrowsError(try r.receive(&trace, frame, device: "changed"))
            XCTAssertThrowsError(try trace.receive(frame, stored: true, signer: other, device: "phone", now: 30, bytes: r.file()))
            for fault in 0...10 {
                var wrong = frame
                switch fault {
                case 0: wrong.sentAt = LinkTime(milliseconds: 21)
                case 1: wrong.sentAt = LinkTime(milliseconds: 36)
                case 2: wrong.generation = 0
                case 3: wrong.acknowledges = 1
                case 4: wrong.role = .assistant
                case 5: wrong.originDevice = "other"
                case 6: wrong.attachedTo = "other"
                case 7: wrong.messageID = frame.messageID == nil ? "extra" : nil
                case 8: wrong.number = 2
                case 9: wrong.body = .chat("unexpected")
                default: wrong.part = .init(index: 1, count: 2, group: "other")
                }
                XCTAssertThrowsError(try r.receive(&trace, wrong))
            }
            try r.receive(&trace, frame)
        }
    }

    func testEarlyOfflineRejectsMismatchedProgressResultAndAck() throws {
        let r = try EarlyReadings()
        var trace = try r.sent(progress: false)
        for frame in try [r.answer(id: r.other), r.answer(gen: 1), r.answer(seq: 2),
                          r.answer(extra: [.init("ok", .bool(true))]), r.answer("not_saved"), r.answer("accepted"),
                          r.answer("uncertain"), r.answer("result")] {
            XCTAssertThrowsError(try r.receive(&trace, frame))
        }
        try r.receive(&trace, r.answer())
        let op = r.request.operation
        let extra = r.base.work.identity
        let key = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let keyed = try AssistantIdentity(id: extra.id, generation: extra.generation, key: key)
        let fields: [LinkJSON.Member] = [.init("ok", .bool(true)), .init("code", .string("applied"))]
        for frame in try [r.ack(r.other), r.answer("result"), r.answer("result", gen: 1, extra: fields),
                          r.answer("result", seq: 2, extra: fields), r.answer("result", extra: fields + [.init("text", .string("extra"))]),
                          r.reply(r.other), r.reply(pairing: 2), r.reply(result: .init(for: op, code: .failed)),
                          r.reply(result: .init(for: op, code: .applied, resolved: keyed, revision: 18)),
                          r.reply(result: .init(for: op, code: .applied, resolved: extra, revision: 19))] {
            XCTAssertThrowsError(try r.receive(&trace, frame))
        }
        for frame in try [r.ack(), r.reply()] {
            var branch = trace
            try r.receive(&branch, frame)
            XCTAssertThrowsError(try r.receive(&branch, frame))
            XCTAssertThrowsError(try r.receive(&branch, r.answer()))
            XCTAssertFalse(branch.confirmed(r.after))
        }
    }

    func testEarlyOfflineNoGrantOrUnpairedDecision() throws {
        let r = try EarlyReadings()
        let offer = try PairingOffer(payload: String(decoding: sample([local]), as: UTF8.self))
        let computer = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let device = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let extra = try AssistantIdentity(id: "extra-2", generation: "added-9", key: offer.assistant)
        let enroll = try AssistantOperation(operationID: r.request.operation.operationID, computer: computer,
                                            target: extra, revision: 18, action: .enroll(device: device))
        let grant = try AssistantEnrollment.grant(for: enroll.request(id: r.first, pairing: 1),
            result: .init(for: enroll, code: .applied, revision: 18), offer: offer, now: LinkTime(seconds: now))
        let unexpected = LinkEnvelope(body: .control(grant), sentAt: LinkTime(milliseconds: 25))
        var trace = try r.sent()
        XCTAssertThrowsError(try r.receive(&trace, unexpected, stored: false))
        XCTAssertThrowsError(try r.receive(&trace, unexpected))
        var ackOnly = trace
        try r.receive(&ackOnly, r.ack())
        XCTAssertThrowsError(try r.publish(&ackOnly, r.receipt))
        XCTAssertThrowsError(try ackOnly.sent("read", at: 26, bytes: r.file(queued: false), journal: r.journal(r.pending)))
        try r.receive(&trace, r.reply())
        try r.publish(&trace, r.receipt, queued: true)
        XCTAssertThrowsError(try r.publish(&trace, r.receipt))
        XCTAssertThrowsError(try r.receive(&trace, r.frames(r.after, fresh: true)[0]))
        XCTAssertThrowsError(try trace.finish(bytes: r.file(queued: false, have: 1), journal: r.journal(r.after)))
    }

    func testEarlyOfflineRequiresFreshCorrelatedDiscovery() throws {
        let r = try EarlyReadings()
        let original = try r.decided(ackFirst: false)
        let frames = try r.frames(r.after, fresh: true)
        let bytes = try r.file(queued: false, have: 1)
        let saved = try r.journal(r.asking)
        var trace = original
        XCTAssertThrowsError(try r.receive(&trace, frames[0]))
        XCTAssertThrowsError(try r.publish(&trace, r.after))
        for index in 0..<3 {
            try trace.sent("read-\(index)", at: 26, bytes: bytes, journal: saved)
            XCTAssertFalse(trace.confirmed(r.after))
        }
        let before = try r.frames(r.request.before, fresh: false)
        for var stale in before {
            stale.sentAt = LinkTime(milliseconds: 30)
            XCTAssertThrowsError(try r.receive(&trace, stale))
        }
        var changed = r.after
        changed.operations.directory = r.request.directory
        var branch = trace
        XCTAssertThrowsError(try r.receive(&branch, r.frames(changed, fresh: true)[1]))
        for frame in frames.reversed() {
            try r.receive(&trace, frame)
            XCTAssertThrowsError(try r.receive(&trace, frame))
            XCTAssertFalse(trace.confirmed(r.after))
        }
        var stale = r.after
        stale.stateAskedAt = 20
        XCTAssertThrowsError(try r.publish(&trace, stale))
        var wrong = r.after
        wrong.operations.receipt = try AssistantOperationResult(for: r.request.operation, code: .applied,
            resolved: AssistantIdentity(id: "other", generation: "other", key: nil), revision: 18)
        XCTAssertThrowsError(try r.publish(&trace, wrong))
        try r.publish(&trace, r.after)
        XCTAssertTrue(trace.confirmed(r.after))
        XCTAssertFalse(trace.confirmed(wrong))
    }

    func testEarlyOfflineOriginalAndRecoveryStillRejectDirectRepeat() throws {
        var original = try ResendReadings(.original)
        XCTAssertFalse(original.traffic.sent("repeat", progress: original.progress))
        XCTAssertFalse(try original.receive(original.answer("in_progress")))
        var recovery = try ResendReadings()
        XCTAssertTrue(recovery.traffic.sent("repeat", progress: recovery.progress))
        XCTAssertTrue(try recovery.receive(recovery.answer("in_progress")))
        let r = recovery.readings
        let reply = LinkEnvelope(body: .control(try r.reply(r.first)), sentAt: LinkTime(milliseconds: 23),
                                 messageID: "abcdef0123456789", number: 1)
        XCTAssertFalse(recovery.receive(reply))
        XCTAssertFalse(recovery.receive(LinkEnvelope(body: .control(try r.ack(r.first, 1)), sentAt: LinkTime(milliseconds: 23))))
        XCTAssertFalse(recovery.traffic.complete)
    }
}

/// A single HTTP upgrade on the connected stream. No redirect, proxy
/// negotiation, extension or subprotocol. SHA-1 is the RFC 6455 accept field.
private enum LoopbackWebSocket {
    static func accept(_ nonce: String) -> String {
        let bytes = Data((nonce + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        return Data(Insecure.SHA1.hash(data: bytes)).base64EncodedString()
    }

    static func upgraded(_ header: String, nonce: String) -> Bool {
        let lines = header.components(separatedBy: "\r\n")
        guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true else { return false }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return false }
            let key = line[..<colon].lowercased()
            guard fields[key] == nil else { return false }
            fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return fields["upgrade"]?.lowercased() == "websocket" &&
            fields["connection"]?.lowercased() == "upgrade" &&
            fields["sec-websocket-accept"] == accept(nonce) && fields["location"] == nil &&
            fields["sec-websocket-extensions"] == nil && fields["sec-websocket-protocol"] == nil
    }

    enum Frame {
        case more, invalid
        case complete(UInt8, [UInt8])
    }

    /// The exercise needs only complete, unmasked server text, ping and pong.
    static func take(_ input: inout [UInt8]) -> Frame {
        guard input.count >= 2 else { return .more }
        let kind = input[0]
        guard kind == 0x81 || kind == 0x89 || kind == 0x8a, input[1] < 128 else { return .invalid }
        var count = Int(input[1])
        var offset = 2
        if count >= 126 {
            guard kind == 0x81 else { return .invalid }
            offset = count == 126 ? 4 : 10
            guard input.count >= offset else { return .more }
            let size = input[2..<offset].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard size >= (offset == 4 ? 126 : 65536), size <= UInt64(RelayWire.maximumFrameBytes) else {
                return .invalid
            }
            count = Int(size)
        }
        guard input.count >= offset + count else { return .more }
        let bytes = Array(input[offset..<(offset + count)])
        input.removeFirst(offset + count)
        if kind == 0x81, String(bytes: bytes, encoding: .utf8) == nil { return .invalid }
        return .complete(kind, bytes)
    }
}

extension ComputerLoopbackTests {
    func testUpgradeRefusesRedirectionAndWrongAccept() {
        let nonce = "dGhlIHNhbXBsZSBub25jZQ=="
        let header = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        XCTAssertTrue(LoopbackWebSocket.upgraded(header, nonce: nonce))
        XCTAssertFalse(LoopbackWebSocket.upgraded(header, nonce: "different"))
        XCTAssertFalse(LoopbackWebSocket.upgraded(header + "\r\nLocation: /other", nonce: nonce))
        XCTAssertFalse(LoopbackWebSocket.upgraded(header.replacingOccurrences(of: "101", with: "302"), nonce: nonce))
    }

    func testFrameBoundsAndRefusal() {
        var input: [UInt8] = [0x81, 2, 65]
        guard case .more = LoopbackWebSocket.take(&input) else { return XCTFail("Partial frame consumed") }
        input += [66, 0x89, 0]
        guard case .complete(0x81, let body) = LoopbackWebSocket.take(&input), body == [65, 66],
              case .complete(0x89, _) = LoopbackWebSocket.take(&input), input.isEmpty else {
            return XCTFail("Frame boundary lost")
        }
        let bad: [[UInt8]] = [[0x82, 0], [0x81, 128], [0x81, 1, 0xff], [0x89, 126],
                              [0x81, 127, 0, 0, 0, 0, 0, 1, 0, 1]]
        for var bytes in bad {
            guard case .invalid = LoopbackWebSocket.take(&bytes) else { return XCTFail("Invalid frame accepted") }
        }
    }
}

// The second destination is local input. There is deliberately no initializer
// taking an address, directory entry or delegated offer.
private struct WorkPin: Sendable {
    let relay: RelayAddress

    init?(_ bytes: [UInt8], beside main: RelayAddress) {
        guard (4...5).contains(bytes.count), bytes.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(String(decoding: bytes, as: UTF8.self)), port >= 1024,
              String(port).utf8.elementsEqual(bytes), Int(port) != main.port,
              let address = RelayAddress("ws://127.0.0.1:\(port)/") else { return nil }
        relay = address
    }
}

private enum WorkFailure: Error {
    case connection, discovery, submission, queue, evidence, reservation, chat, drain

    var reason: String {
        switch self {
        case .connection: return "Joined link or handshake refused"
        case .discovery: return "Fresh joined discovery missing"
        case .submission: return "Creation admission refused"
        case .queue: return "Unexpected numbered phone item"
        case .evidence: return "Joined reply or grant refused"
        case .reservation: return "First-key handoff incomplete"
        case .chat: return "Work chat isolation failed"
        case .drain: return "Joined exchange did not drain"
        }
    }
}

private struct WorkRoster {
    // The enrollment result resolves the identity at the request revision.
    // Only First's subsequent directory can publish a newer revision.
    enum Publication {
        case sameRevision, nextRevision

        func matches(_ revision: Int64, after creation: Int64) -> Bool {
            switch self {
            case .sameRevision: return revision == creation
            case .nextRevision:
                let (next, overflow) = creation.addingReportingOverflow(1)
                return !overflow && revision == next
            }
        }
    }

    let request: WaitingRequest
    let created: AssistantOperationResult

    func accepts(_ directory: ComputerDirectory, resolved: AssistantIdentity? = nil, allowOff: Bool = false,
                 publication: Publication = .sameRevision) -> Bool {
        let original = request.directory
        let expected: Publication = resolved == nil ? .sameRevision : publication
        guard request.applied(created), let revision = created.revision, directory.computer == original.computer,
              expected.matches(directory.revision, after: revision), directory.name.utf8.elementsEqual(original.name.utf8),
              directory.reason == original.reason, directory.entries.count == 2,
              directory.entries.first == original.entries.first, let row = directory.entries.last,
              row.name == "Work", row.character == .ginger, row.identity == (resolved ?? created.target),
              row.identity.id == created.target.id, row.identity.generation == created.target.generation,
              (resolved == nil) == (row.identity.key == nil) else { return false }
        return AutomaticEnrollment.Request.reachable(row) || (allowOff && resolved == nil && row.state == .off)
    }

    // The automatic refresh retires the transient enrollment result. The
    // original create receipt stays on First, while Work has only a picker.
    func keyedReports(first: AssistantDesk.Report, work: AssistantDesk.Report, binding: LinkAssociation) -> Bool {
        let owner = request.access.owner
        guard binding.computer == request.directory.computer, binding.mainPhone.hex == owner.scope.device,
              binding.mainPairing == owner.pairing, let key = binding.target.key,
              first.access?.owner == owner, first.access != request.access, first.receipt == created,
              let directory = first.directory, accepts(directory, resolved: binding.target, publication: .nextRevision),
              first.picker?.json == request.before.operations.picker?.json,
              let extra = work.access?.owner, extra.pairing == 1, extra.scope.wipe == 0,
              extra.scope.assistant == key.hex, extra.scope.device == binding.device.hex,
              work.directory == nil, work.receipt == nil,
              let picker = try? WaitingRequest.picker(binding.computer, binding.target),
              work.picker?.json == picker.json else { return false }
        return [first, work].allSatisfy {
            !$0.refreshing && $0.pending == nil && !$0.retryable && $0.enrolling == nil && $0.enrollmentResult == nil
        }
    }
}

/// One numbered item as it leaves the real phone. Require an empty predecessor
/// stream and the sole successor in the right link document.
private struct WorkItem {
    let owner: AssistantJournal.Owner
    let number: Int64
    let id: String
    let issued: Int64
    let command: ControlMessage?
    private(set) var acknowledged = false
    private(set) var result: AssistantOperationResult?
    private(set) var replyID: String?
    private(set) var replyAt: Int64?
    private(set) var grant: AssistantOperationResult?
    private(set) var expiry: Int64?

    static let question = "Work question"
    static let answer = "Work answer"

    static func document(_ bytes: [UInt8], owner: AssistantJournal.Owner, relay: RelayAddress,
                         name: String, next: Int64, have: Int64, count: Int) -> LinkJSON? {
        guard owner.pairing == 1, owner.scope.wipe == 0,
              let file = try? LinkJSON.parse(bytes: bytes, maximumBytes: 65_535),
              file.members?.count == 12, file.member("v") == .integer(1), file.member("paired") == .bool(true),
              file.member("assistant") == .string(owner.scope.assistant), file.member("name") == .string(name),
              file.member("relays") == .array([.string(relay.canonical)]), file.member("erase") == .array([]),
              file.member("pairing") == .integer(1), file.member("gen") == .integer(0),
              file.member("session") == .integer(1), file.member("next") == .integer(next),
              file.member("have") == .integer(have), file.member("items")?.arrayValue?.count == count else { return nil }
        return file
    }

    init(bytes: [UInt8], owner: AssistantJournal.Owner, relay: RelayAddress, number: Int64,
         since: Int64, now: Int64, chat: Bool = false) throws {
        guard number == 1 || (number == 2 && !chat),
              let file = Self.document(bytes, owner: owner, relay: relay, name: chat ? "Work" : "First",
                                       next: number + 1, have: number - 1, count: 1),
              let item = file.member("items")?.arrayValue?.first, item.members?.count == 7,
              item.member("seq") == .integer(number), item.member("gen") == .integer(0),
              let id = item.member("mid")?.stringValue, let content = item.member("content")?.stringValue,
              let at = item.member("at")?.integerValue, since <= at, at <= now,
              item.member("tags") == .array([
                .array([.string("bl"), .string(LinkEnvelope.version)]), .array([.string("mid"), .string(id)]),
                .array([.string("gen"), .string("0")]), .array([.string("ts"), .string(String(at))])
              ]) else { throw WorkFailure.queue }
        if chat {
            guard item.member("kind") == .integer(Int64(DirectMessage.chatKind)),
                  LinkHex.decode(id)?.count == 8, content == Self.question else { throw WorkFailure.chat }
            command = nil
        } else {
            guard item.member("kind") == .integer(Int64(LinkEnvelope.controlKind)), id.hasPrefix("ao."),
                  let token = UUID(uuidString: String(id.dropFirst(3))), id == "ao." + token.uuidString,
                  let message = try? ControlMessage(content: content),
                  let assistant = try? LinkPublicKey(hex: owner.scope.assistant),
                  let operation = try? AssistantOperation(request: message, assistant: assistant, pairing: owner.pairing),
                  UUID(uuidString: operation.operationID)?.uuidString == operation.operationID,
                  token.uuidString != operation.operationID,
                  try operation.request(id: id, pairing: owner.pairing).encoded().utf8.elementsEqual(content.utf8)
            else { throw WorkFailure.queue }
            command = message
        }
        self.owner = owner
        self.number = number
        self.id = id
        issued = at
    }

    func enrolling(_ roster: WorkRoster, in directory: ComputerDirectory, after create: WorkItem) -> Bool {
        guard number == 2, owner == roster.request.access.owner, create.owner == owner,
              create.number == 1, create.acknowledged, create.result == roster.created,
              roster.accepts(directory), let command, let operation = try? AssistantOperation(request: command),
              operation.target == roster.created.target, operation.matches(directory),
              case .enroll(let device) = operation.action, device.hex != owner.scope.device,
              device.hex != owner.scope.assistant else { return false }
        return Set([create.id, id, "ao." + roster.request.operation.operationID, "ao." + operation.operationID]).count == 4
    }

    // Only keep the public binding and expiry. Never retain the grant.
    mutating func receive(_ frame: LinkEnvelope, stored: Bool, signer: LinkPublicKey, device: String,
                          pin: WorkPin, now: LinkTime) throws {
        let at = frame.sentAt.milliseconds
        guard signer.hex == owner.scope.assistant, device == owner.scope.device,
              at >= issued, at <= now.milliseconds, now.milliseconds - issued < 45_000,
              expiry.map({ now.seconds < $0 }) ?? true,
              frame.generation == nil, frame.acknowledges == nil, frame.part == nil, frame.attachedTo == nil,
              frame.originDevice == nil, frame.fileClass == nil, frame.fileName == nil else { throw WorkFailure.evidence }
        if let position = frame.number {
            guard stored, position == number, replyID == nil, let mid = frame.messageID, mid != id,
                  LinkHex.decode(mid)?.count == 8 else { throw WorkFailure.evidence }
            if let command {
                guard frame.role == nil, case .control(let message) = frame.body,
                      let receipt = try? AssistantOperationResult(reply: message, for: command, assistant: signer,
                                                                  pairing: owner.pairing),
                      receipt.code == .applied, try receipt.reply(to: command) == message,
                      grant == nil || grant == receipt else { throw WorkFailure.evidence }
                let operation = try AssistantOperation(request: command)
                if number == 2 {
                    guard receipt.kind == .enroll, receipt.revision == operation.revision else { throw WorkFailure.evidence }
                } else {
                    guard receipt.kind == .create, receipt.target.key == nil,
                          receipt.revision == operation.revision.map({ $0 + 1 }) else { throw WorkFailure.evidence }
                }
                result = receipt
            } else {
                guard frame.role == .assistant, case .chat(let text) = frame.body,
                      text == Self.answer else { throw WorkFailure.chat }
            }
            replyID = mid
            replyAt = at
            return
        }
        guard frame.messageID == nil, frame.role == nil, case .control(let message) = frame.body else {
            throw WorkFailure.evidence
        }
        if message.has("grant") {
            guard !stored, number == 2, grant == nil, let command,
                  message.transport(sentBy: .assistant) == .ephemeral,
                  let json = message.value("grant")?.member("result"),
                  let claim = try? AssistantOperationResult(json: json), result == nil || result == claim,
                  let operation = try? AssistantOperation(request: command), claim.revision == operation.revision,
                  let offer = try? AssistantEnrollment.offer(in: message, for: command, result: claim,
                                                            main: signer, pairing: owner.pairing, now: now),
                  offer.name == "Work", offer.relays == [pin.relay.canonical],
                  try offer.payload() == message.value("grant")?.member("offer")?.stringValue
            else { throw WorkFailure.evidence }
            grant = claim
            expiry = offer.expiresAt
            return
        }
        var fields: [LinkJSON.Member] = [
            .init("mid", .string(id)), .init("gen", .integer(0)), .init("seq", .integer(number)),
            .init("state", .string(command == nil ? "message" : "result"))
        ]
        if command != nil { fields += [.init("ok", .bool(true)), .init("code", .string("applied"))] }
        guard stored, !acknowledged, try message == ControlMessage(.ack, fields) else { throw WorkFailure.evidence }
        acknowledged = true
    }

    func association(at now: LinkTime) -> LinkAssociation? {
        guard number == 2, let result, result == grant, let expiry, now.seconds < expiry,
              now.milliseconds >= issued, now.milliseconds - issued < 45_000,
              let command, let operation = try? AssistantOperation(request: command),
              case .enroll(let device) = operation.action,
              let phone = try? LinkPublicKey(hex: owner.scope.device) else { return nil }
        return try? LinkAssociation(computer: result.computer, mainPhone: phone, mainPairing: owner.pairing,
                                    target: result.target, device: device)
    }

    func matches(_ rows: [ChatRow], sent: UUID) -> Bool {
        guard command == nil, acknowledged, let replyID, let replyAt, rows.count == 2,
              let question = rows.first, let answer = rows.last, question.localID == sent.uuidString,
              question.localID != answer.localID, UUID(uuidString: answer.localID) != nil,
              rows.allSatisfy({ $0.scope == owner.scope && $0.kind == .text && $0.code == nil }) else { return false }
        return question.direction == .outgoing && question.role == "user" && question.number == nil &&
            question.itemID == id && question.text == Self.question && question.state == .accepted &&
            question.sentAt <= issued && answer.direction == .incoming && answer.role == "assistant" &&
            answer.number == 1 && answer.itemID == replyID && answer.sentAt == replyAt &&
            answer.text == Self.answer && answer.state == .shown
    }
}

// Value controls only. Never feed these inputs to a host or a socket.
private struct WorkSamples {
    let source: EarlyReadings
    let roster: WorkRoster
    let pin: WorkPin
    let resolved: AssistantIdentity
    let device: LinkPublicKey
    let enrollment: WorkItem
    let receipt: LinkEnvelope
    let grant: LinkEnvelope
    let time = LinkTime(milliseconds: 50)

    init() throws {
        let source = try EarlyReadings()
        self.source = source
        let relay = try XCTUnwrap(RelayAddress(source.relay))
        let pin = try XCTUnwrap(WorkPin(Array("23457".utf8), beside: relay))
        self.pin = pin
        let phone = try LinkSecretKey(bytes: Array(repeating: 2, count: 32)).publicKey
        let work = try LinkSecretKey(bytes: Array(repeating: 3, count: 32)).publicKey
        let device = try LinkSecretKey(bytes: Array(repeating: 4, count: 32)).publicKey
        self.device = device
        let scope = ChatScope(assistant: source.main.hex, device: phone.hex, wipe: 0)
        let owner = AssistantJournal.Owner(scope: scope, pairing: 1)
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: owner))
        desk.refresh()
        var before = source.request.before
        before.scope = scope
        before.operations.access = desk.report.access
        let request = try XCTUnwrap(WaitingRequest(main: source.main, before: before,
                                                   operation: source.request.operation, since: 20))
        roster = WorkRoster(request: request, created: source.base.result)
        let target = source.base.result.target
        let resolved = try AssistantIdentity(id: target.id, generation: target.generation, key: work)
        self.resolved = resolved
        let operation = try AssistantOperation(operationID: "12345678-0000-4000-8000-000000000002",
            computer: source.main, target: target, revision: 18, action: .enroll(device: device))
        let command = try operation.request(id: source.other, pairing: 1)
        let file = try source.file(have: 1, next: 3, id: source.other, at: 40, number: 2, content: command.encoded())
        enrollment = try WorkItem(bytes: file, owner: owner, relay: relay, number: 2, since: 35, now: 41)
        let result = try AssistantOperationResult(for: operation, code: .applied, resolved: resolved, revision: 18)
        receipt = try LinkEnvelope(body: .control(result.reply(to: command)), sentAt: time,
                                   messageID: "abcdef0123456790", number: 2)
        let offer = try PairingOffer(assistant: work, relays: [pin.relay.canonical],
            secret: Array(repeating: 8, count: PairingOffer.secretBytes), name: "Work", expiresAt: 20)
        grant = try LinkEnvelope(body: .control(AssistantEnrollment.grant(for: command, result: result,
                                                                         offer: offer, now: time)), sentAt: time)
    }

    func directory(_ state: ComputerDirectory.State, target: AssistantIdentity? = nil,
                   revision: Int64 = 18) throws -> ComputerDirectory {
        let row = try ComputerDirectory.Entry(identity: target ?? roster.created.target, character: .ginger,
                                              name: "Work", state: state)
        return try ComputerDirectory(computer: source.main, revision: revision, name: "Desktop", reason: nil,
                                     entries: roster.request.directory.entries + [row])
    }

    func take(_ frame: LinkEnvelope, into item: inout WorkItem, stored: Bool = true) throws {
        try item.receive(frame, stored: stored, signer: source.main, device: roster.request.read.scope.device,
                         pin: pin, now: time)
    }

    func creation() throws -> WorkItem {
        let relay = try XCTUnwrap(RelayAddress(source.relay))
        var item = try WorkItem(bytes: source.file(), owner: roster.request.access.owner, relay: relay,
                                number: 1, since: 20, now: 22)
        try take(source.ack(), into: &item)
        try take(source.reply(), into: &item)
        return item
    }
}

extension ComputerLoopbackTests {
    func testWorkOfflineCanonicalIndependentPortOnly() throws {
        let main = try XCTUnwrap(LoopbackOffer(sample([local]), now: now))
        for port in ["1024", "9999", "10000", "65535"] {
            let pin = try XCTUnwrap(WorkPin(Array(port.utf8), beside: main.relay))
            XCTAssertTrue(pin.relay.canonical == "ws://127.0.0.1:\(port)/")
        }
        for bad in ["", "0", "1023", "65536", "999999", "01024", "+1024", "-1024", "1024\n",
                    "1024\r", "1024 ", " 1024", "1024\0", "１０２４", "23456", local, "localhost:1024"] {
            XCTAssertTrue(WorkPin(Array(bad.utf8), beside: main.relay) == nil)
        }
        XCTAssertTrue(WorkPin([49, 48, 50, 52, 255], beside: main.relay) == nil)
    }

    func testWorkOfflineOnlyReachableUnresolvedCreationIsEligible() throws {
        let s = try WorkSamples()
        let create = try s.creation()
        let live = try s.directory(.free)
        XCTAssertTrue(s.enrollment.enrolling(s.roster, in: live, after: create))
        XCTAssertTrue(try s.roster.accepts(s.directory(.working)))
        XCTAssertTrue(try s.roster.accepts(s.directory(.off), allowOff: true))
        let foreign = try AssistantIdentity(id: s.resolved.id, generation: "replacement", key: nil)
        for directory in try [s.directory(.off), s.directory(.unknown), s.directory(.free, revision: 19),
                              s.directory(.free, target: s.resolved), s.directory(.free, target: foreign)] {
            XCTAssertFalse(s.enrollment.enrolling(s.roster, in: directory, after: create))
        }
        XCTAssertTrue(try s.roster.accepts(s.directory(.free, target: s.resolved), resolved: s.resolved))
        XCTAssertFalse(s.roster.accepts(live, resolved: s.resolved))
        XCTAssertFalse(s.roster.request.rediscovered(live, result: s.roster.created))
        XCTAssertTrue(try s.roster.request.rediscovered(s.directory(.off), result: s.roster.created))
    }

    func testWorkOfflineRequiresBothHalvesInEitherOrderOnce() throws {
        let s = try WorkSamples()
        for grantFirst in [false, true] {
            var item = s.enrollment
            try s.take(grantFirst ? s.grant : s.receipt, into: &item, stored: !grantFirst)
            XCTAssertTrue(item.association(at: s.time) == nil)
            try s.take(grantFirst ? s.receipt : s.grant, into: &item, stored: grantFirst)
            let binding = try XCTUnwrap(item.association(at: s.time))
            XCTAssertTrue(binding.device == s.device && binding.target == s.resolved &&
                          binding.mainPhone.hex == s.roster.request.read.scope.device && binding.mainPairing == 1)
            XCTAssertThrowsError(try s.take(s.grant, into: &item, stored: false))
            XCTAssertThrowsError(try s.take(s.receipt, into: &item))
            XCTAssertTrue(item.association(at: LinkTime(seconds: 20)) == nil)
        }
    }

    func testWorkOfflineRejectsLateForeignRedirectedAndMisnumberedEvidence() throws {
        let s = try WorkSamples()
        var item = s.enrollment
        let phone = item.owner.scope.device
        let wrong = try XCTUnwrap(WorkPin(Array("23458".utf8), beside: s.pin.relay))
        XCTAssertThrowsError(try s.take(s.grant, into: &item))
        XCTAssertThrowsError(try s.take(s.receipt, into: &item, stored: false))
        XCTAssertThrowsError(try item.receive(s.grant, stored: false, signer: s.source.main,
                                               device: phone, pin: wrong, now: s.time))
        XCTAssertThrowsError(try item.receive(s.grant, stored: false, signer: s.source.main,
                                               device: phone, pin: s.pin, now: LinkTime(seconds: 20)))
        XCTAssertThrowsError(try item.receive(s.receipt, stored: true, signer: s.device,
                                               device: phone, pin: s.pin, now: s.time))
        XCTAssertThrowsError(try item.receive(s.receipt, stored: true, signer: s.source.main,
                                               device: s.device.hex, pin: s.pin, now: s.time))
        var bad = s.receipt
        bad.number = 1
        XCTAssertThrowsError(try s.take(bad, into: &item))
        bad = s.receipt
        bad.sentAt = LinkTime(milliseconds: 39)
        XCTAssertThrowsError(try s.take(bad, into: &item))
        XCTAssertThrowsError(try s.take(s.source.ack(), into: &item))
        XCTAssertTrue(item.result == nil && item.grant == nil && !item.acknowledged)
    }

    func testWorkOfflineGrantCannotSubstituteDevicePairingAttemptOrKey() throws {
        let s = try WorkSamples()
        let command = try XCTUnwrap(s.enrollment.command)
        let operation = try AssistantOperation(request: command)
        let foreign = try LinkSecretKey(bytes: Array(repeating: 5, count: 32)).publicKey
        let otherPhone = try AssistantOperation(operationID: operation.operationID, computer: operation.computer,
            target: operation.target, revision: operation.revision, action: .enroll(device: foreign))
        let otherKey = try AssistantIdentity(id: s.resolved.id, generation: s.resolved.generation, key: foreign)
        func grant(_ request: ControlMessage, _ target: AssistantIdentity, revision: Int64 = 18) throws -> LinkEnvelope {
            let result = try AssistantOperationResult(for: operation, code: .applied, resolved: target, revision: revision)
            let key = try XCTUnwrap(target.key)
            let offer = try PairingOffer(assistant: key, relays: [s.pin.relay.canonical],
                secret: Array(repeating: 9, count: PairingOffer.secretBytes), name: "Work", expiresAt: 20)
            let control = try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: s.time)
            return LinkEnvelope(body: .control(control), sentAt: s.time)
        }
        let alternatives = try [
            grant(otherPhone.request(id: s.enrollment.id, pairing: 1), s.resolved),
            grant(operation.request(id: s.enrollment.id, pairing: 2), s.resolved),
            grant(operation.request(id: s.source.first, pairing: 1), s.resolved),
            grant(command, otherKey), grant(command, s.resolved, revision: 19)
        ]
        for candidate in alternatives {
            var item = s.enrollment
            try s.take(s.receipt, into: &item)
            XCTAssertThrowsError(try s.take(candidate, into: &item, stored: false))
            XCTAssertTrue(item.association(at: s.time) == nil)
        }
        var reversed = s.enrollment
        try s.take(grant(command, otherKey), into: &reversed, stored: false)
        XCTAssertThrowsError(try s.take(s.receipt, into: &reversed))
        XCTAssertTrue(reversed.association(at: s.time) == nil)
    }

    func testWorkOfflineOnlySecondItemAfterDrainedCreation() throws {
        let s = try WorkSamples()
        let relay = try XCTUnwrap(RelayAddress(s.source.relay))
        let content = try XCTUnwrap(s.enrollment.command?.encoded())
        func accepted(have: Int64 = 1, next: Int64 = 3, sequence: Int64 = 2,
                      session: Int64 = 1, at: Int64 = 40, attempt: String? = nil) throws -> Bool {
            let file = try s.source.file(have: have, next: next, id: attempt ?? s.enrollment.id,
                                         session: session, at: at, number: sequence, content: content)
            return (try? WorkItem(bytes: file, owner: s.enrollment.owner, relay: relay, number: 2,
                                  since: 35, now: 41)) != nil
        }
        XCTAssertTrue(try accepted())
        XCTAssertFalse(try accepted(have: 0))
        XCTAssertFalse(try accepted(next: 4))
        XCTAssertFalse(try accepted(sequence: 1))
        XCTAssertFalse(try accepted(session: 2))
        XCTAssertFalse(try accepted(at: 34))
        XCTAssertFalse(try accepted(at: 42))
        XCTAssertFalse(try accepted(attempt: s.source.first))
    }

    func testWorkOfflineOnlyTheReservedChatCanSettle() throws {
        let s = try WorkSamples()
        let key = try XCTUnwrap(s.resolved.key)
        let scope = ChatScope(assistant: key.hex, device: s.device.hex, wipe: 0)
        let mid = "1234567890abcdef"
        let reply = "abcdef1234567890"
        let raw = try s.source.file(id: mid, content: WorkItem.question)
        let file = try LinkJSON.parse(bytes: raw, maximumBytes: 65_535)
        let original = try XCTUnwrap(file.member("items")?.arrayValue?.first?.members)
        let item = LinkJSON.object(original.map { $0.name == "kind" ? .init("kind", .integer(14)) : $0 })
        let members = try XCTUnwrap(file.members)
        let bytes = LinkJSON.object(members.map { field -> LinkJSON.Member in
            switch field.name {
            case "assistant": return .init(field.name, .string(key.hex))
            case "name": return .init(field.name, .string("Work"))
            case "relays": return .init(field.name, .array([.string(s.pin.relay.canonical)]))
            case "items": return .init(field.name, .array([item]))
            default: return field
            }
        })
        var chat = try WorkItem(bytes: Array(bytes.encoded().utf8), owner: .init(scope: scope, pairing: 1),
                                relay: s.pin.relay, number: 1, since: 20, now: 22, chat: true)
        let ack = try s.source.answer("message", id: mid)
        let answer = LinkEnvelope(body: .chat(WorkItem.answer), sentAt: s.time, messageID: reply, number: 1, role: .assistant)
        XCTAssertThrowsError(try s.take(answer, into: &chat))
        for frame in [ack, answer] {
            try chat.receive(frame, stored: true, signer: key, device: s.device.hex, pin: s.pin, now: s.time)
        }
        let sent = try XCTUnwrap(UUID(uuidString: s.roster.request.operation.operationID))
        var rows = [
            ChatRow(localID: sent.uuidString, scope: scope, direction: .outgoing, number: nil, itemID: mid,
                    role: "user", kind: .text, text: WorkItem.question, sentAt: 20, state: .accepted, code: nil),
            ChatRow(localID: String(s.source.first.dropFirst(3)), scope: scope, direction: .incoming, number: 1,
                    itemID: reply, role: "assistant", kind: .text, text: WorkItem.answer, sentAt: 50, state: .shown, code: nil)
        ]
        XCTAssertTrue(chat.matches(rows, sent: sent))
        XCTAssertFalse(chat.matches(rows + rows, sent: sent))
        rows[1].scope = s.roster.request.read.scope
        XCTAssertFalse(chat.matches(rows, sent: sent))
        rows[1].scope = scope
        rows[0].state = .settled
        XCTAssertFalse(chat.matches(rows, sent: sent))
    }
}

// Exercise the desk's real pin and refresh against a single in-memory
// journal. Only value controls use this store, never a PhoneHost.
private final class KeyedJournal: AssistantOperationStore {
    private(set) var value: AssistantJournal

    init(_ initial: AssistantJournal) { value = initial }

    func bindAssistant(_ identity: AssistantIdentity, computer: LinkPublicKey, device: LinkPublicKey) throws {
        throw AssistantJournal.Failure.invalid
    }

    func boundAssistants(device: LinkPublicKey) throws -> Set<String> { [] }

    func assistantJournal(_ owner: AssistantJournal.Owner) throws -> AssistantJournal {
        guard owner == value.owner else { throw AssistantJournal.Failure.invalid }
        return value
    }

    func saveAssistantJournal(_ journal: AssistantJournal) throws {
        guard journal.owner == value.owner else { throw AssistantJournal.Failure.invalid }
        value = try AssistantJournal(owner: journal.owner, encoded: journal.encoded())
    }

    func refresh(_ desk: inout AssistantDesk, at now: Int64, directory: ComputerDirectory?,
                 picker: PickerSnapshot) throws {
        let signer = try LinkPublicKey(hex: value.owner.scope.assistant)
        func answer(_ request: ControlMessage, section: String, field: String, json: LinkJSON) throws -> ControlMessage {
            let id = try XCTUnwrap(request.requestID)
            return try ControlMessage(.state, [
                .init("id", .string(id)), .init("v", .integer(1)),
                .init("sections", .object([.init(section, .object([.init(field, json)]))]))
            ])
        }
        desk.refresh()
        let read = desk.next(.directory, now: now, id: "ad.directory-\(now)")
        if let directory {
            let response = try answer(XCTUnwrap(read), section: "assistants", field: "computer", json: directory.json)
            XCTAssertTrue(desk.take(response, from: signer, now: now, store: self))
            XCTAssertTrue(desk.report.directory == directory)
        } else {
            XCTAssertNil(read)
        }
        let menu = try XCTUnwrap(desk.next(.picker, now: now, id: "ad.picker-\(now)"))
        let response = try answer(menu, section: "providers", field: "picker", json: picker.json)
        XCTAssertTrue(desk.take(response, from: signer, now: now, store: self))
        XCTAssertTrue(!desk.report.refreshing && desk.report.picker?.json == picker.json)
    }
}

private extension WorkSamples {
    func resolvedItem(grantFirst: Bool = false) throws -> WorkItem {
        var item = enrollment
        try take(grantFirst ? grant : receipt, into: &item, stored: !grantFirst)
        XCTAssertNil(item.association(at: time))
        try take(grantFirst ? receipt : grant, into: &item, stored: grantFirst)
        return item
    }
}

extension ComputerLoopbackTests {
    func testKeyedOfflinePinThenRediscoverAndKeepCreationReceipt() throws {
        let s = try WorkSamples()
        let create = try s.creation()
        let roster = s.roster
        let initial = roster.request.directory
        let off = try s.directory(.off)
        let live = try s.directory(.free)
        let keyed = try s.directory(.free, target: s.resolved, revision: 19)
        XCTAssertEqual(initial.revision, 17)
        XCTAssertTrue(roster.accepts(off, allowOff: true, publication: .nextRevision))
        XCTAssertFalse(s.enrollment.enrolling(roster, in: off, after: create))
        XCTAssertTrue(s.enrollment.enrolling(roster, in: live, after: create))
        let item = try s.resolvedItem()
        let result = try XCTUnwrap(item.result)
        let binding = try XCTUnwrap(item.association(at: s.time))
        XCTAssertTrue(item.grant == result && result.revision == 18 && binding.target == s.resolved)
        XCTAssertTrue(binding.device == s.device && binding.mainPhone.hex == create.owner.scope.device)

        var saved = AssistantJournal(owner: create.owner)
        try saved.observe(initial)
        let receipt = try XCTUnwrap(create.result)
        saved.receipt = receipt
        saved.advance(to: receipt.revision)
        let journal = KeyedJournal(saved)
        let picker = try XCTUnwrap(roster.request.before.operations.picker)
        var first = AssistantDesk()
        first.restore(saved)
        try journal.refresh(&first, at: 1_000, directory: off, picker: picker)
        let unkeyed = journal.value
        try journal.refresh(&first, at: 2_000, directory: live, picker: picker)
        XCTAssertTrue(journal.value == unkeyed && unkeyed.revision == 18)
        let access = try XCTUnwrap(first.report.access)
        first.enrollment(roster.created.target, result: result)
        try first.pinFirstKey(result, store: journal)
        first.enrollment(nil, result: result)
        XCTAssertNil(first.report.directory)
        XCTAssertTrue(journal.value.revision == 18 && journal.value.roster != unkeyed.roster)
        let pinned = journal.value
        try journal.refresh(&first, at: 3_000, directory: keyed, picker: picker)
        XCTAssertTrue(first.report.access != access && first.report.enrollmentResult == nil)
        XCTAssertTrue(journal.value.revision == 19 && journal.value.roster == pinned.roster)
        XCTAssertTrue(journal.value.receipt == roster.created && journal.value.receipt?.revision == 18)

        let key = try XCTUnwrap(binding.target.key)
        let scope = ChatScope(assistant: key.hex, device: binding.device.hex, wipe: 0)
        var extra = AssistantJournal(owner: .init(scope: scope, pairing: 1))
        try extra.bind(binding.computer, binding.target)
        let other = KeyedJournal(extra)
        var work = AssistantDesk()
        work.restore(extra)
        try other.refresh(&work, at: 3_000, directory: nil, picker: WaitingRequest.picker(binding.computer, binding.target))
        XCTAssertTrue(other.value == extra && extra.revision == 0 && extra.receipt == nil && extra.roster == nil)
        XCTAssertTrue(roster.keyedReports(first: first.report, work: work.report, binding: binding))
    }

    func testKeyedOfflineOnlyKeyPublicationAdvancesAndOldModeStaysExact() throws {
        let s = try WorkSamples()
        for revision: Int64 in [17, 18, 19, 20] {
            let off = try s.directory(.off, revision: revision)
            let live = try s.directory(.working, revision: revision)
            let keyed = try s.directory(.working, target: s.resolved, revision: revision)
            XCTAssertEqual(s.roster.accepts(off, allowOff: true, publication: .nextRevision), revision == 18)
            XCTAssertEqual(s.roster.accepts(live, publication: .nextRevision), revision == 18)
            XCTAssertFalse(s.roster.accepts(keyed, allowOff: true, publication: .nextRevision))
            XCTAssertFalse(s.roster.accepts(live, resolved: s.resolved, publication: .nextRevision))
            XCTAssertEqual(s.roster.accepts(keyed, resolved: s.resolved, publication: .nextRevision), revision == 19)
            XCTAssertEqual(s.roster.accepts(keyed, resolved: s.resolved), revision == 18)
        }
        for state in [ComputerDirectory.State.off, .unknown] {
            let stopped = try s.directory(state, target: s.resolved, revision: 19)
            XCTAssertFalse(s.roster.accepts(stopped, resolved: s.resolved, publication: .nextRevision))
        }
        let jumped = try AssistantOperationResult(for: s.roster.request.operation, code: .applied,
            resolved: s.roster.created.target, revision: 19)
        let wrong = WorkRoster(request: s.roster.request, created: jumped)
        XCTAssertFalse(try wrong.accepts(s.directory(.free, revision: 19), publication: .nextRevision))
        XCTAssertFalse(try wrong.accepts(s.directory(.free, target: s.resolved, revision: 20),
                                         resolved: s.resolved, publication: .nextRevision))
        XCTAssertFalse(WorkRoster.Publication.nextRevision.matches(.min, after: .max))
        XCTAssertTrue(WorkRoster.Publication.nextRevision.matches(.max, after: Int64.max - 1))
    }

    func testKeyedOfflineRejectsForeignComputerAndReplacedRows() throws {
        let s = try WorkSamples()
        let original = try s.directory(.free, target: s.resolved, revision: 19)
        let main = try XCTUnwrap(original.entries.first)
        let work = try XCTUnwrap(original.entries.last)
        let foreign = try LinkSecretKey(bytes: Array(repeating: 5, count: 32)).publicKey
        func accepted(_ rows: [ComputerDirectory.Entry], computer: LinkPublicKey? = nil,
                      name: String = "Desktop", reason: ComputerDirectory.Block? = nil) throws -> Bool {
            let directory = try ComputerDirectory(computer: computer ?? original.computer, revision: 19,
                                                   name: name, reason: reason, entries: rows)
            return s.roster.accepts(directory, resolved: s.resolved, publication: .nextRevision)
        }
        XCTAssertTrue(try accepted([main, work]))
        XCTAssertFalse(try accepted([main, work], name: "Other"))
        XCTAssertFalse(try accepted([main, work], reason: .unavailable))
        let other = try AssistantIdentity(id: "default", generation: main.identity.generation, key: foreign)
        XCTAssertFalse(try accepted([.init(identity: other, character: .bree, name: "First", state: .free), work],
                                    computer: foreign))
        let replaced = try AssistantIdentity(id: "default", generation: "replaced", key: original.computer)
        XCTAssertFalse(try accepted([.init(identity: replaced, character: .bree, name: "First", state: .free), work]))
        XCTAssertFalse(try accepted([.init(identity: main.identity, character: .bree, name: "First", state: .working), work]))
        for target in try [
            AssistantIdentity(id: s.resolved.id, generation: s.resolved.generation, key: foreign),
            AssistantIdentity(id: s.resolved.id, generation: "replaced", key: s.resolved.key),
            AssistantIdentity(id: "other", generation: s.resolved.generation, key: s.resolved.key)
        ] {
            XCTAssertFalse(try accepted([main, .init(identity: target, character: .ginger, name: "Work", state: .free)]))
        }
        XCTAssertFalse(try accepted([main, .init(identity: s.resolved, character: .tofu, name: "Work", state: .free)]))
        XCTAssertFalse(try accepted([main, .init(identity: s.resolved, character: .ginger, name: "Other", state: .free)]))
        let third = try AssistantIdentity(id: "other", generation: "third", key: nil)
        XCTAssertFalse(try accepted([main, work, .init(identity: third, character: .tofu, name: "Other", state: .free)]))
    }

    func testKeyedOfflineRejectsAdvancedOrCrossedEnrollmentHalves() throws {
        let s = try WorkSamples()
        let command = try XCTUnwrap(s.enrollment.command)
        let operation = try AssistantOperation(request: command)
        let other = try LinkSecretKey(bytes: Array(repeating: 5, count: 32)).publicKey
        let replaced = try AssistantIdentity(id: s.resolved.id, generation: s.resolved.generation, key: other)
        let crossed = try AssistantOperation(operationID: s.roster.created.operationID, computer: operation.computer,
            target: operation.target, revision: 18, action: operation.action)
        let alternatives: [(AssistantOperation, AssistantIdentity, Int64)] = [
            (operation, s.resolved, 19), (operation, s.resolved, 20),
            (operation, replaced, 18), (crossed, s.resolved, 18)
        ]
        for (request, target, revision) in alternatives {
            let attempt = try request.request(id: s.enrollment.id, pairing: 1)
            let result = try AssistantOperationResult(for: request, code: .applied, resolved: target, revision: revision)
            let receipt = try LinkEnvelope(body: .control(result.reply(to: attempt)), sentAt: s.time,
                                           messageID: s.receipt.messageID, number: 2)
            let offer = try PairingOffer(assistant: XCTUnwrap(target.key), relays: [s.pin.relay.canonical],
                secret: Array(repeating: 8, count: PairingOffer.secretBytes), name: "Work", expiresAt: 20)
            let grant = try LinkEnvelope(body: .control(AssistantEnrollment.grant(for: attempt, result: result,
                                                                                 offer: offer, now: s.time)), sentAt: s.time)
            var grantFirst = s.enrollment
            var receiptFirst = s.enrollment
            if target == replaced {
                // Either key alone is well formed. It cannot complete the
                // other key's exchange in either arrival order.
                try s.take(s.grant, into: &grantFirst, stored: false)
                try s.take(s.receipt, into: &receiptFirst)
            }
            XCTAssertThrowsError(try s.take(receipt, into: &grantFirst))
            XCTAssertThrowsError(try s.take(grant, into: &receiptFirst, stored: false))
            XCTAssertNil(grantFirst.association(at: s.time))
            XCTAssertNil(receiptFirst.association(at: s.time))
        }
    }

    func testKeyedOfflineRejectsPrematureLateAndRepeatedEvidence() throws {
        let s = try WorkSamples()
        for grantFirst in [true, false] {
            var item = s.enrollment
            let early = grantFirst ? s.grant : s.receipt
            var late = grantFirst ? s.receipt : s.grant
            try s.take(early, into: &item, stored: !grantFirst)
            XCTAssertNil(item.association(at: s.time))
            late.sentAt = LinkTime(milliseconds: 39)
            XCTAssertThrowsError(try s.take(late, into: &item, stored: grantFirst))
            late.sentAt = s.time
            XCTAssertThrowsError(try item.receive(late, stored: grantFirst, signer: s.source.main,
                device: s.enrollment.owner.scope.device, pin: s.pin, now: LinkTime(seconds: 20)))
            XCTAssertNil(item.association(at: s.time))
            var complete = try s.resolvedItem(grantFirst: grantFirst)
            XCTAssertTrue(complete.association(at: s.time)?.target == s.resolved)
            XCTAssertNil(complete.association(at: LinkTime(seconds: 20)))
            XCTAssertThrowsError(try s.take(early, into: &complete, stored: !grantFirst))
        }
    }

    func testKeyedOfflineRejectsCrossedReportsDevicesAndReceipts() throws {
        let s = try WorkSamples()
        let item = try s.resolvedItem(grantFirst: true)
        let binding = try XCTUnwrap(item.association(at: s.time))
        let key = try XCTUnwrap(binding.target.key)
        let scope = ChatScope(assistant: key.hex, device: binding.device.hex, wipe: 0)
        func report(_ owner: AssistantJournal.Owner) -> AssistantDesk.Report {
            var desk = AssistantDesk()
            desk.restore(AssistantJournal(owner: owner))
            desk.refresh()
            var report = desk.report
            report.refreshing = false
            return report
        }
        var first = report(s.enrollment.owner)
        first.directory = try s.directory(.free, target: binding.target, revision: 19)
        first.receipt = s.roster.created
        first.picker = s.roster.request.before.operations.picker
        var work = report(.init(scope: scope, pairing: 1))
        work.picker = try WaitingRequest.picker(s.source.main, binding.target)
        func accepted(_ primary: AssistantDesk.Report, _ extra: AssistantDesk.Report) -> Bool {
            s.roster.keyedReports(first: primary, work: extra, binding: binding)
        }
        XCTAssertTrue(accepted(first, work))
        XCTAssertFalse(accepted(work, first))
        var bad = first
        bad.receipt = item.result
        XCTAssertFalse(accepted(bad, work))
        bad.receipt = try AssistantOperationResult(for: s.roster.request.operation, code: .applied,
            resolved: s.roster.created.target, revision: 19)
        XCTAssertFalse(accepted(bad, work))
        bad = first
        bad.access = s.roster.request.access
        XCTAssertFalse(accepted(bad, work))
        bad = first
        bad.enrollmentResult = item.result
        XCTAssertFalse(accepted(bad, work))
        bad = first
        bad.directory = try s.directory(.free, target: binding.target, revision: 18)
        XCTAssertFalse(accepted(bad, work))
        bad = work
        bad.receipt = first.receipt
        XCTAssertFalse(accepted(first, bad))
        bad = work
        bad.directory = first.directory
        XCTAssertFalse(accepted(first, bad))
        bad = work
        bad.picker = first.picker
        XCTAssertFalse(accepted(first, bad))
        bad = work
        var crossed = scope
        crossed.device = binding.mainPhone.hex
        bad.access = report(.init(scope: crossed, pairing: 1)).access
        XCTAssertFalse(accepted(first, bad))
    }
}

/// First can opt into the early exchange through the off reading at R+1.
/// The joined monitor still checks every ordinary send and reply.
private struct WorkCreation {
    private enum Ticket { case original, drained, requeued }
    private var early: EarlyExchange?
    private var awaitingOK: String?
    private var ticket = Ticket.original
    private(set) var verified = false
    var complete: Bool { early == nil }

    init(requiring early: EarlyExchange? = nil) {
        self.early = early
    }

    var owner: AssistantJournal.Owner? { early?.request?.access.owner }

    mutating func arm(_ request: WaitingRequest, intent: AssistantDesk.Intent?, access: AssistantDesk.Access,
                      report: RemoteDesk.Report, device: String?, sessions: Int?, bytes: [UInt8]) throws {
        guard var early else { return }
        guard let intent, let device, let sessions else { throw WorkFailure.submission }
        try early.arm(request, device: device, sessions: sessions, bytes: bytes)
        try early.admit(intent, using: access, in: report)
        self.early = early
    }

    // Called only for a positive relay OK that removed this exact pending
    // publication. Also require the host to have retired the original ticket.
    mutating func accepted(_ wrap: String) {
        if awaitingOK == wrap { awaitingOK = nil }
    }

    mutating func publish(_ state: PhoneHost.Snapshot, bytes: [UInt8], journal: AssistantJournal, now: Int64) throws {
        guard var early else { return }
        try early.publish(state, bytes: bytes, journal: journal, now: now)
        // PhoneHost publishes after tick queues a new ticket, before the
        // hub's next turn can wrap it. The numbered queue stays at one.
        if early.sends == 7, awaitingOK == nil {
            guard state.unanswered == 1 else { throw WorkFailure.queue }
            switch (ticket, state.waitingPublishes) {
            case (.original, 1): break
            case (.original, 0), (.drained, 0): ticket = .drained
            case (.drained, 1), (.requeued, 1): ticket = .requeued
            default: throw WorkFailure.queue
            }
        }
        self.early = early
    }

    /// Only a new, verified durable publication can advance this count.
    /// The peer must independently open both wraps on the same live writer.
    mutating func sent(_ wrap: String, recipient: LinkPublicKey, at now: Int64, bytes: [UInt8]?,
                       journal: AssistantJournal?, extra: Bool, creation: WorkItem?) throws {
        guard var early else {
            if extra { throw WorkFailure.queue }
            return
        }
        guard recipient == early.main, extra == (early.sends == 7) else { throw WorkFailure.queue }
        if extra {
            // PhoneLink schedules the first retry from the stored issue
            // time. This observation never drives the ticker.
            guard ticket == .requeued, awaitingOK == nil, let creation, !creation.acknowledged, creation.result == nil,
                  let request = early.request, creation.owner == request.access.owner, creation.number == 1,
                  creation.id == journal?.attempts.first,
                  try creation.command == request.operation.request(id: creation.id, pairing: creation.owner.pairing),
                  LinkTime(milliseconds: creation.issued).adding(seconds: 5).milliseconds <= now,
                  let bytes, let relay = RelayAddress(early.relay),
                  let held = try? WorkItem(bytes: bytes, owner: creation.owner, relay: relay, number: 1,
                                          since: request.read.since, now: now),
                  held.id == creation.id, held.issued == creation.issued, held.command == creation.command
            else { throw WorkFailure.queue }
        }
        try early.sent(wrap, at: now, bytes: bytes, journal: journal)
        if early.sends == 7 || early.sends == 8 { awaitingOK = wrap }
        self.early = early
    }

    mutating func receive(_ frame: LinkEnvelope, stored: Bool, signer: LinkPublicKey, device: String,
                          now: Int64, bytes: [UInt8]?) throws -> Bool {
        guard var early else { return false }
        let progress = early.received == 6
        if progress && awaitingOK != nil { throw WorkFailure.evidence }
        try early.receive(frame, stored: stored, signer: signer, device: device, now: now, bytes: bytes)
        self.early = early
        return progress
    }

    mutating func refreshOff(_ report: RemoteDesk.Report, creation: WorkItem?, cumulative: Int64) throws {
        guard !verified else { throw WorkFailure.discovery }
        guard let early else { return }
        guard early.confirmed(report), awaitingOK == nil, cumulative == 1, let creation,
              early.matchesCreation(creation) else { throw WorkFailure.evidence }
        self.early = nil
        verified = true
    }
}

private extension EarlyExchange {
    func matchesCreation(_ item: WorkItem) -> Bool {
        item.owner == request?.access.owner && item.number == 1 && item.id == attempt && item.issued == issued &&
            item.acknowledged && item.result == result && item.replyAt == resultAt
    }
}

// Only gift wraps count here. Relay OKs and deletion events are checked
// separately against the exact sets of published and delivered event IDs.
private struct KeyedRepeatTraffic: Equatable {
    var sent = 0
    var ephemeralSent = 0
    var received = 0
    var ephemeralReceived = 0

    func matches(first: Bool, creation: WorkCreation) -> Bool {
        guard creation.complete, creation.verified == first else { return false }
        if first {
            // Three bootstrap, ten reads, two create wraps and one enrollment.
            return self == Self(sent: 16, ephemeralSent: 3, received: 18, ephemeralReceived: 1)
        }
        return self == Self(sent: 7, ephemeralSent: 2, received: 8, ephemeralReceived: 0)
    }
}

// Value controls only. Use the same initial directory and numbered item as
// the early controls, with a clock spanning the first automatic retry.
private struct KeyedRepeatSample {
    let source: EarlyReadings
    let pin: WorkPin
    var creation: WorkItem
    var proof: WorkCreation

    init(accepted: Bool = true, drained: Bool = true, requeued: Bool = true, requireRepeat: Bool = true) throws {
        let r = try EarlyReadings()
        source = r
        let relay = try XCTUnwrap(RelayAddress(r.relay))
        pin = try XCTUnwrap(WorkPin(Array("23457".utf8), beside: relay))
        let bytes = try r.file()
        creation = try WorkItem(bytes: bytes, owner: r.request.access.owner, relay: relay, number: 1, since: 20, now: 21)
        var proof = requireRepeat ? WorkCreation(requiring: try r.initial()) : WorkCreation()
        try proof.arm(r.request, intent: .submit(r.request.operation), access: r.request.access,
                      report: r.request.before, device: "phone", sessions: 0, bytes: r.file(queued: false, next: 1))
        let journal = try r.journal(r.pending)
        var snapshot = r.snapshot(r.pending, queued: true)
        snapshot.waitingPublishes = 1
        try proof.publish(snapshot, bytes: bytes, journal: journal, now: 21)
        try proof.sent("original", recipient: r.main, at: 21, bytes: bytes, journal: journal, extra: false, creation: nil)
        proof.accepted(accepted ? "original" : "unrelated")
        if drained { snapshot.waitingPublishes = 0 }
        try proof.publish(snapshot, bytes: bytes, journal: journal, now: 22)
        if requeued {
            snapshot.waitingPublishes = 1
            try proof.publish(snapshot, bytes: bytes, journal: journal, now: 5021)
        }
        self.proof = proof
    }

    mutating func resend(_ wrap: String = "repeat", at: Int64 = 5021, bytes: [UInt8]? = nil,
                         journal: AssistantJournal? = nil, accepted: Bool = true) throws {
        try proof.sent(wrap, recipient: source.main, at: at, bytes: bytes ?? source.file(),
                       journal: journal ?? source.journal(source.pending), extra: true, creation: creation)
        if accepted { proof.accepted(wrap) }
    }

    mutating func take(_ frame: LinkEnvelope, at: Int64 = 5022, now: Int64? = nil, stored: Bool = true,
                       bytes: [UInt8]? = nil) throws -> Bool {
        var frame = frame
        frame.sentAt = LinkTime(milliseconds: at)
        return try proof.receive(frame, stored: stored, signer: source.main, device: "phone",
                                 now: now ?? at, bytes: bytes ?? source.file())
    }

    mutating func publish(_ report: RemoteDesk.Report, queued: Bool = false, now: Int64 = 5035) throws {
        let state = source.snapshot(report, queued: queued)
        try proof.publish(state, bytes: source.file(queued: queued, have: state.storedThrough),
                          journal: source.journal(report), now: now)
    }

    mutating func decided(ackFirst: Bool) throws -> RemoteDesk.Report {
        let r = source
        try resend()
        XCTAssertTrue(try take(r.answer()))
        try publish(r.pending, queued: true, now: 5022)
        let ack = try r.ack()
        let reply = try r.reply()
        let frames = ackFirst ? [ack, reply] : [reply, ack]
        for var frame in frames {
            frame.sentAt = LinkTime(milliseconds: 5023)
            let file = try r.file(queued: !creation.acknowledged, have: creation.result == nil ? 0 : 1)
            XCTAssertFalse(try take(frame, at: 5023, bytes: file))
            try creation.receive(frame, stored: true, signer: r.main, device: "phone", pin: pin,
                                 now: LinkTime(milliseconds: 5023))
            var report = creation.result == nil ? r.pending : r.receipt
            report.operations.retryable = creation.result == nil
            try publish(report, queued: !creation.acknowledged, now: 5023)
        }
        try publish(r.asking, now: 5025)
        var after = r.after
        after.stateAskedAt = 5025
        after.stateAt = 5031
        let file = try r.file(queued: false, have: 1)
        let journal = try r.journal(r.asking)
        let fresh = try r.frames(after, fresh: true)
        for index in fresh.indices {
            try proof.sent("fresh-\(index)", recipient: r.main, at: 5026, bytes: file, journal: journal,
                           extra: false, creation: creation)
        }
        for frame in fresh { XCTAssertFalse(try take(frame, at: 5030, bytes: file)) }
        return after
    }
}

extension ComputerLoopbackTests {
    func testKeyedRepeatOfflineRequiresFullCreationInEitherAckOrder() throws {
        for ackFirst in [true, false] {
            var sample = try KeyedRepeatSample()
            let after = try sample.decided(ackFirst: ackFirst)
            let item = sample.creation
            XCTAssertFalse(sample.proof.complete)
            XCTAssertThrowsError(try sample.proof.refreshOff(after, creation: item, cumulative: 1))
            try sample.publish(after)
            XCTAssertThrowsError(try sample.proof.refreshOff(after, creation: item, cumulative: 0))
            XCTAssertThrowsError(try sample.proof.refreshOff(after, creation: nil, cumulative: 1))
            try sample.proof.refreshOff(after, creation: item, cumulative: 1)
            XCTAssertTrue(sample.proof.complete && sample.proof.verified)
            XCTAssertThrowsError(try sample.proof.refreshOff(after, creation: item, cumulative: 1))
            XCTAssertTrue(item.acknowledged && item.result == sample.source.base.result)
            XCTAssertThrowsError(try sample.resend("late", at: 5036))
        }
    }

    func testKeyedRepeatOfflineDiskAndSubmissionCannotReplaceSend() throws {
        var sample = try KeyedRepeatSample()
        let r = sample.source
        XCTAssertThrowsError(try sample.proof.arm(r.request, intent: .submit(r.request.operation),
            access: r.request.access, report: r.request.before, device: "phone", sessions: 0, bytes: r.file()))
        XCTAssertThrowsError(try sample.take(r.answer()))
        XCTAssertThrowsError(try sample.take(r.ack()))
        XCTAssertThrowsError(try sample.take(r.reply()))
        XCTAssertThrowsError(try sample.publish(r.receipt))
        XCTAssertFalse(sample.proof.complete)
    }

    func testKeyedRepeatOfflineRequiresAcceptedTicketAndFreshWrapWhenDue() throws {
        var unaccepted = try KeyedRepeatSample(accepted: false)
        XCTAssertThrowsError(try unaccepted.resend())
        var waiting = try KeyedRepeatSample(drained: false)
        XCTAssertThrowsError(try waiting.resend())
        var noTicket = try KeyedRepeatSample(requeued: false)
        XCTAssertThrowsError(try noTicket.resend())
        var sample = try KeyedRepeatSample()
        XCTAssertThrowsError(try sample.resend("original"))
        XCTAssertThrowsError(try sample.resend("initial-0"))
        XCTAssertThrowsError(try sample.resend(at: 5020))
        try sample.resend(accepted: false)
        let r = sample.source
        sample.proof.accepted("original")
        XCTAssertThrowsError(try sample.take(r.answer()))
        sample.proof.accepted("repeat")
        XCTAssertTrue(try sample.take(r.answer()))
    }

    func testKeyedRepeatOfflineRequiresUnchangedItemJournalAndSession() throws {
        let original = try KeyedRepeatSample()
        let r = original.source
        let changed = try AssistantOperation(operationID: r.request.operation.operationID, computer: r.main,
            target: r.request.operation.target, revision: 17, action: .create(name: "Other", character: .ginger, choice: nil))
        let other = try changed.request(id: r.first, pairing: 1)
        for file in try [r.file(content: other.encoded()), r.file(id: r.other), r.file(at: 22), r.file(tag: r.other),
                         r.file(session: 2), r.file(wipe: 1), r.file(pairing: 2), r.file(number: 2),
                         r.file(queued: false), r.file(have: 1), r.file(next: 3)] {
            var sample = original
            XCTAssertThrowsError(try sample.resend(bytes: file))
        }
        var sample = original
        var journal = try r.journal(r.pending)
        journal.pending = changed
        XCTAssertThrowsError(try sample.resend(journal: journal))
        journal.pending = r.request.operation
        journal.attempts.append(r.other)
        XCTAssertThrowsError(try sample.resend(journal: journal))
        let otherKey = try XCTUnwrap(WorkSamples().resolved.key)
        XCTAssertThrowsError(try sample.proof.sent("repeat", recipient: otherKey, at: 5021, bytes: r.file(),
            journal: r.journal(r.pending), extra: true, creation: original.creation))
        var state = r.snapshot(r.pending, queued: true)
        state.sessions += 1
        XCTAssertThrowsError(try sample.proof.publish(state, bytes: r.file(), journal: r.journal(r.pending), now: 5021))
    }

    func testKeyedRepeatOfflineRefusesExtraSendAndMissingOrLateProgress() throws {
        var sample = try KeyedRepeatSample()
        let r = sample.source
        try sample.resend()
        XCTAssertThrowsError(try sample.resend("third"))
        XCTAssertThrowsError(try sample.take(r.ack()))
        XCTAssertThrowsError(try sample.take(r.reply()))
        XCTAssertThrowsError(try sample.publish(r.receipt))
        XCTAssertTrue(try sample.take(r.answer()))
        XCTAssertThrowsError(try sample.take(r.answer()))
        XCTAssertThrowsError(try sample.resend("third"))
        XCTAssertFalse(try sample.take(r.ack(), at: 5023))
        XCTAssertThrowsError(try sample.take(r.answer(), at: 5024))
        XCTAssertThrowsError(try sample.resend("after-ack", at: 5024))
        XCTAssertFalse(sample.proof.complete)
    }

    func testKeyedRepeatOfflineOnlyCorrelatedDurableProgress() throws {
        var sample = try KeyedRepeatSample()
        let r = sample.source
        try sample.resend()
        for wrong in try [r.answer(id: r.other), r.answer(gen: 1), r.answer(seq: 2), r.answer("uncertain"),
                          r.answer("accepted"), r.answer(extra: [.init("ok", .bool(true))])] {
            XCTAssertThrowsError(try sample.take(wrong))
        }
        let progress = try r.answer()
        XCTAssertThrowsError(try sample.take(progress, stored: false))
        XCTAssertThrowsError(try sample.take(progress, at: 5020))
        XCTAssertThrowsError(try sample.take(progress, at: 5036, now: 5035))
        XCTAssertThrowsError(try sample.take(progress, bytes: r.file(queued: false)))
        var numbered = progress
        numbered.messageID = "abcdef0123456789"
        numbered.number = 1
        XCTAssertThrowsError(try sample.take(numbered))
        var crossed = progress
        crossed.sentAt = LinkTime(milliseconds: 5022)
        let other = try XCTUnwrap(WorkSamples().resolved.key)
        XCTAssertThrowsError(try sample.proof.receive(crossed, stored: true, signer: other, device: "phone",
                                                       now: 5023, bytes: r.file()))
        XCTAssertThrowsError(try sample.proof.receive(crossed, stored: true, signer: r.main, device: "other",
                                                       now: 5023, bytes: r.file()))
        XCTAssertTrue(try sample.take(progress))
        XCTAssertThrowsError(try sample.take(r.reply(r.other), at: 5023))
        XCTAssertThrowsError(try sample.take(r.ack(r.other), at: 5023))
        XCTAssertFalse(sample.proof.complete)
    }

    func testKeyedRepeatOfflineOriginalSelectorStillRefusesRepeatAndProgress() throws {
        var sample = try KeyedRepeatSample(requeued: false, requireRepeat: false)
        let r = sample.source
        XCTAssertThrowsError(try sample.resend())
        let progress = try r.answer()
        XCTAssertFalse(try sample.take(progress))
        var item = sample.creation
        XCTAssertThrowsError(try item.receive(progress, stored: true, signer: r.main, device: "phone",
                                             pin: sample.pin, now: LinkTime(milliseconds: 5022)))
        try item.receive(r.ack(), stored: true, signer: r.main, device: "phone",
                         pin: sample.pin, now: LinkTime(milliseconds: 23))
        try item.receive(r.reply(), stored: true, signer: r.main, device: "phone",
                         pin: sample.pin, now: LinkTime(milliseconds: 23))
        XCTAssertTrue(item.acknowledged && item.result == r.base.result)
    }

    func testKeyedRepeatOfflineRequiresBothExactRelayTotalsAndObservedRepeat() throws {
        var sample = try KeyedRepeatSample()
        let after = try sample.decided(ackFirst: true)
        try sample.publish(after)
        let first = KeyedRepeatTraffic(sent: 16, ephemeralSent: 3, received: 18, ephemeralReceived: 1)
        let work = KeyedRepeatTraffic(sent: 7, ephemeralSent: 2, received: 8, ephemeralReceived: 0)
        XCTAssertFalse(first.matches(first: true, creation: sample.proof))
        XCTAssertFalse(first.matches(first: true, creation: WorkCreation()))
        try sample.proof.refreshOff(after, creation: sample.creation, cumulative: 1)
        XCTAssertTrue(first.matches(first: true, creation: sample.proof))
        XCTAssertTrue(work.matches(first: false, creation: WorkCreation()))
        XCTAssertFalse(work.matches(first: false, creation: sample.proof))
        let fields: [WritableKeyPath<KeyedRepeatTraffic, Int>] = [\.sent, \.ephemeralSent, \.received, \.ephemeralReceived]
        for field in fields {
            for delta in [-1, 1] {
                var main = first
                var extra = work
                main[keyPath: field] += delta
                extra[keyPath: field] += delta
                XCTAssertFalse(main.matches(first: true, creation: sample.proof))
                XCTAssertFalse(extra.matches(first: false, creation: WorkCreation()))
            }
        }
    }
}

// Only the last eligible pass through the final wait matters. Each pass
// stops at the same first unmet condition as the joined exercise.
private struct KeyedDrainWait {
    enum Gap: String, CaseIterable {
        case route, activeLink, capture, ticket, revoked, aiReport, rows, sent, installation, scanner, catalog
        case submitting, pairing, approvals, scans, consent
        case live, scope, report, reportScope, assistant, chat, device, key, saves, wipe, owner, ownerScope
        case caughtUp, replies, reads, asking, refreshing, accessScope, readDevice, readAssistant, epoch, readWipe
        case request, response, reversed, stale, state, stateMatch, picker, pickerMatch, directory, roundCount
        case label, active, chatLoaded, relayCount, relay, address, up, connects, failures, refused
        case pendingOK, accepted, stored, unanswered, publishes, operation, retryable, isolated, held, sending
        case bytes, document
        case creation, deletions, presence, item, ack, reply, cumulative, writing, binding, chatProof
        case pinned, creationAck, result, grant
        case unavailable

        static func workReading(_ report: RemoteDesk.Report, since: @autoclosure () -> Int64, state: RemoteState?,
                                picker: PickerSnapshot?) -> Self? {
            guard let asked = report.stateAskedAt else { return .request }
            guard let received = report.stateAt else { return .response }
            guard received >= asked else { return .reversed }
            guard asked >= since() else { return .stale }
            guard state != nil else { return .state }
            guard report.state == state else { return .stateMatch }
            guard picker != nil else { return .picker }
            guard report.operations.picker?.json == picker?.json else { return .pickerMatch }
            guard report.operations.directory == nil else { return .directory }
            return nil
        }

        static func acceptance(pending: Bool, publications: Int, accepted: Int) -> Self? {
            guard !pending else { return .pendingOK }
            return publications == accepted ? nil : .accepted
        }

        static func delivery(pending: Bool, deletable: Bool, presence: Bool, number: Int64?,
                             acknowledged: Bool, replied: Bool, cumulative: Int64, writing: Bool) -> Self? {
            guard !pending else { return .pendingOK }
            guard !deletable else { return .deletions }
            guard presence else { return .presence }
            guard let number else { return .item }
            guard acknowledged else { return .ack }
            guard replied else { return .reply }
            guard cumulative == number else { return .cumulative }
            return writing ? .writing : nil
        }
    }

    enum Step: String, CaseIterable {
        case firstSettled = "Keyed drain FS "
        case workSettled = "Keyed drain WS "
        case firstDrained = "Keyed drain FD "
        case workDrained = "Keyed drain WD "

        func message(_ gap: Gap) -> String { rawValue + gap.rawValue }
    }

    let requireRepeat: Bool
    private var last: (Step, Gap)?

    init(requireRepeat: Bool) {
        self.requireRepeat = requireRepeat
    }

    // Called synchronously on the runner, outside the monitors. A socket
    // can fail between the initial eligibility check and any of these reads.
    mutating func ready(first: @autoclosure () -> Gap?, work: @autoclosure () -> Gap?,
                        firstDrain: @autoclosure () -> Gap?, workDrain: @autoclosure () -> Gap?,
                        eligible: @autoclosure () -> Bool) -> Bool {
        let missing: (Step, Gap)
        if let gap = first() { missing = (.firstSettled, gap) }
        else if let gap = work() { missing = (.workSettled, gap) }
        else if let gap = firstDrain() { missing = (.firstDrained, gap) }
        else if let gap = workDrain() { missing = (.workDrained, gap) }
        else {
            last = nil
            return true
        }
        if requireRepeat, missing.1 != .unavailable, eligible() { last = missing }
        return false
    }

    mutating func takeFailure() -> String? {
        guard let (step, gap) = last else { return nil }
        last = nil
        return step.message(gap)
    }
}

extension ComputerLoopbackTests {
    func testKeyedDrainOfflineStopsAtFirstIncompleteCheck() {
        var wait = KeyedDrainWait(requireRepeat: true)
        func unexpected() -> KeyedDrainWait.Gap? {
            XCTFail("Checked past an incomplete drain")
            return nil
        }
        XCTAssertFalse(wait.ready(first: .route, work: unexpected(), firstDrain: unexpected(),
                                  workDrain: unexpected(), eligible: true))
        XCTAssertEqual(wait.takeFailure(), "Keyed drain FS route")
        XCTAssertFalse(wait.ready(first: nil, work: .reads, firstDrain: unexpected(),
                                  workDrain: unexpected(), eligible: true))
        XCTAssertEqual(wait.takeFailure(), "Keyed drain WS reads")
        XCTAssertFalse(wait.ready(first: nil, work: nil, firstDrain: .deletions,
                                  workDrain: unexpected(), eligible: true))
        XCTAssertEqual(wait.takeFailure(), "Keyed drain FD deletions")
        XCTAssertFalse(wait.ready(first: nil, work: nil, firstDrain: nil, workDrain: .deletions, eligible: true))
        XCTAssertEqual(wait.takeFailure(), "Keyed drain WD deletions")
    }

    func testKeyedDrainOfflineKeepsLastEligibleGapOnce() {
        var wait = KeyedDrainWait(requireRepeat: true)
        XCTAssertFalse(wait.ready(first: nil, work: .asking, firstDrain: nil, workDrain: nil, eligible: false))
        XCTAssertNil(wait.takeFailure())
        XCTAssertFalse(wait.ready(first: nil, work: .asking, firstDrain: nil, workDrain: nil, eligible: true))
        XCTAssertFalse(wait.ready(first: nil, work: nil, firstDrain: nil, workDrain: .cumulative, eligible: true))
        XCTAssertFalse(wait.ready(first: .live, work: nil, firstDrain: nil, workDrain: nil, eligible: false))
        XCTAssertFalse(wait.ready(first: nil, work: .unavailable, firstDrain: nil, workDrain: nil, eligible: true))
        XCTAssertEqual(wait.takeFailure(), "Keyed drain WD cumulative")
        XCTAssertNil(wait.takeFailure())
    }

    func testKeyedDrainOfflineSuccessClearsEarlierGap() {
        var wait = KeyedDrainWait(requireRepeat: true)
        XCTAssertFalse(wait.ready(first: nil, work: nil, firstDrain: nil, workDrain: .chatProof, eligible: true))
        XCTAssertTrue(wait.ready(first: nil, work: nil, firstDrain: nil, workDrain: nil, eligible: true))
        XCTAssertNil(wait.takeFailure())
    }

    func testKeyedDrainOfflineOriginalModesStaySilentAndStrict() {
        var wait = KeyedDrainWait(requireRepeat: false)
        func unexpected() -> Bool {
            XCTFail("Sampled outside keyed repeat")
            return true
        }
        XCTAssertFalse(wait.ready(first: .pendingOK, work: nil, firstDrain: nil, workDrain: nil, eligible: unexpected()))
        XCTAssertFalse(wait.ready(first: nil, work: nil, firstDrain: nil, workDrain: .ack, eligible: unexpected()))
        XCTAssertNil(wait.takeFailure())
        XCTAssertTrue(wait.ready(first: nil, work: nil, firstDrain: nil, workDrain: nil, eligible: unexpected()))
        XCTAssertNil(wait.takeFailure())
    }

    func testKeyedDrainOfflineWorkReadingRequiresFreshStateAndPicker() throws {
        let sample = try EarlyReadings()
        var report = sample.after
        report.operations.directory = nil
        let asked = try XCTUnwrap(report.stateAskedAt)
        let state = try XCTUnwrap(report.state)
        let picker = try XCTUnwrap(report.operations.picker)
        func gap() -> KeyedDrainWait.Gap? {
            KeyedDrainWait.Gap.workReading(report, since: asked, state: state, picker: picker)
        }
        XCTAssertNil(gap())
        XCTAssertEqual(KeyedDrainWait.Gap.workReading(report, since: asked, state: nil, picker: picker), .state)
        XCTAssertEqual(KeyedDrainWait.Gap.workReading(report, since: asked, state: state, picker: nil), .picker)
        report.stateAskedAt = nil
        XCTAssertEqual(gap(), .request)
        report.stateAskedAt = asked - 1
        XCTAssertEqual(gap(), .stale)
        report.stateAskedAt = asked
        report.stateAt = nil
        XCTAssertEqual(gap(), .response)
        report.stateAt = asked - 1
        XCTAssertEqual(gap(), .reversed)
        report.stateAt = asked
        XCTAssertNil(gap())
        report.state = sample.pending.state
        XCTAssertEqual(gap(), .stateMatch)
        report.state = state
        report.operations.picker = nil
        XCTAssertEqual(gap(), .pickerMatch)
        report.operations.picker = picker
        report.operations.directory = sample.after.operations.directory
        XCTAssertEqual(gap(), .directory)
    }

    func testKeyedDrainOfflineSeparatesRelayAcceptanceAndDelivery() {
        typealias Gap = KeyedDrainWait.Gap
        XCTAssertNil(Gap.acceptance(pending: false, publications: 2, accepted: 2))
        XCTAssertEqual(Gap.acceptance(pending: true, publications: 2, accepted: 2), .pendingOK)
        for count in [1, 3] {
            XCTAssertEqual(Gap.acceptance(pending: false, publications: 2, accepted: count), .accepted)
        }
        func gap(pending: Bool = false, deletable: Bool = false, presence: Bool = true, number: Int64? = 1,
                 ack: Bool = true, reply: Bool = true, cumulative: Int64 = 1, writing: Bool = false) -> Gap? {
            Gap.delivery(pending: pending, deletable: deletable, presence: presence, number: number,
                         acknowledged: ack, replied: reply, cumulative: cumulative, writing: writing)
        }
        XCTAssertNil(gap())
        XCTAssertNil(gap(number: 2, cumulative: 2))
        XCTAssertEqual(gap(pending: true, deletable: true), .pendingOK)
        XCTAssertEqual(gap(deletable: true), .deletions)
        XCTAssertEqual(gap(presence: false), .presence)
        XCTAssertEqual(gap(number: nil), .item)
        XCTAssertEqual(gap(ack: false), .ack)
        XCTAssertEqual(gap(reply: false), .reply)
        XCTAssertEqual(gap(cumulative: 0), .cumulative)
        XCTAssertEqual(gap(cumulative: 2), .cumulative)
        XCTAssertEqual(gap(number: 2), .cumulative)
        XCTAssertEqual(gap(writing: true), .writing)
    }

    func testKeyedDrainOfflineBoundedLiteralVocabulary() {
        for step in KeyedDrainWait.Step.allCases {
            for gap in KeyedDrainWait.Gap.allCases {
                let bytes = step.message(gap).utf8
                XCTAssertLessThanOrEqual(bytes.count, 32)
                XCTAssertTrue(bytes.allSatisfy { $0 == 32 || (65...90).contains($0) || (97...122).contains($0) })
            }
        }
    }
}

#if BRIGLIA_COMPUTER_LOOPBACK
private extension LoopbackOffer {
    enum Fixture: String {
        case first = "ComputerLoopback.fixture"
        case work = "WorkLoopback.fixture"
    }

    static func injected() -> LoopbackOffer? {
        guard let bytes = fixture(.first) else { return nil }
        return LoopbackOffer(bytes, now: SystemLinkClock().now().seconds)
    }

    static func fixture(_ fixture: Fixture) -> [UInt8]? {
        let name = fixture.rawValue
        let limit = fixture == .work ? 5 : PairingOffer.maximumPayloadBytes
        let root = Bundle(for: ComputerLoopbackTests.self).bundleURL
        guard root.isFileURL, root.pathExtension == "xctest" else { return nil }
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        let directory = Darwin.open(root.path, flags | O_DIRECTORY)
        guard directory >= 0 else { return nil }
        defer { Darwin.close(directory) }

        var plist = stat()
        var entry = stat()
        guard fstatat(directory, "Info.plist", &plist, AT_SYMLINK_NOFOLLOW) == 0,
              plist.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0, admissible(entry),
              entry.st_size <= off_t(limit) else { return nil }
        let file = Darwin.open(root.appendingPathComponent(name, isDirectory: false).path, flags)
        guard file >= 0 else { return nil }
        defer { Darwin.close(file) }
        // A case-insensitive lookup must still find this exact leaf.
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = path.withUnsafeMutableBytes { fcntl(file, F_GETPATH, $0.baseAddress!) }
        var opened = stat()
        guard result == 0, String(cString: path).split(separator: "/").last == Substring(name),
              fstat(file, &opened) == 0, unchanged(entry, opened) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(opened.st_size) + 1)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        var extra: UInt8 = 0
        guard count == Int(opened.st_size), Darwin.read(file, &extra, 1) == 0,
              fstat(file, &opened) == 0, unchanged(entry, opened),
              fstatat(directory, name, &opened, AT_SYMLINK_NOFOLLOW) == 0, unchanged(entry, opened) else { return nil }
        bytes.removeLast()
        return bytes
    }
}

/// A nonblocking IPv4 stream avoids even system proxy selection. Neither
/// the offer nor the response can supply a host, path or second connect.
/// The hub times out the handshake. Each turn does bounded work, and
/// close synchronously retires the descriptor even on test cancellation.
private final class DirectSocket: RelaySocket, @unchecked Sendable {
    private let queue = DispatchQueue(label: "ComputerLoopback.socket")
    private let deliver: PinnedSockets.Delivery
    private let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    private var timer: DispatchSourceTimer?
    private var fd: Int32 = -1
    private var connecting = true
    private var open = false
    private var paused = false
    private var input: [UInt8] = []
    private var output: [UInt8] = []

    init(port: UInt16, deliver: @escaping PinnedSockets.Delivery) {
        self.deliver = deliver
        queue.sync {
            guard begin(port) else { finish(report: true); return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.setEventHandler { [weak self] in self?.turn() }
            timer.schedule(deadline: .now(), repeating: .milliseconds(10))
            timer.resume()
        }
    }

    private func begin(_ port: UInt16) -> Bool {
        guard port >= 1024 else { return false }
        fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f000001).bigEndian
        let length = socklen_t(address.sin_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 || errno == EINPROGRESS else { return false }
        connecting = result != 0
        let request = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\n" +
            "Connection: Upgrade\r\nSec-WebSocket-Key: \(nonce)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        output = Array(request.utf8)
        return true
    }

    private func turn() {
        guard fd >= 0 else { return }
        if connecting {
            var status = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let result = Darwin.poll(&status, 1, 0)
            if result == 0 { return }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard result == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
                return finish(report: true)
            }
            connecting = false
        }
        if !output.isEmpty {
            let count = output.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if count > 0 { output.removeFirst(count) }
            else if count == 0 || errno != EAGAIN { return finish(report: true) }
        }
        guard !paused else { return }
        var chunk = [UInt8](repeating: 0, count: 8192)
        let count = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
        if count > 0 { input += chunk.prefix(count) }
        else if count == 0 || errno != EAGAIN { return finish(report: true) }
        guard input.count <= RelayWire.maximumFrameBytes + 10 + chunk.count else { return finish(report: true) }
        if !open {
            guard let end = Data(input).range(of: Data([13, 10, 13, 10])) else {
                if input.count > 8192 { finish(report: true) }
                return
            }
            guard end.upperBound <= 8192, output.isEmpty,
                  let header = String(bytes: input[..<end.lowerBound], encoding: .ascii),
                  LoopbackWebSocket.upgraded(header, nonce: nonce) else { return finish(report: true) }
            input.removeFirst(end.upperBound)
            open = true
            _ = deliver(.opened)
        }
        for _ in 0..<32 {
            guard open else { return }
            switch LoopbackWebSocket.take(&input) {
            case .more: return
            case .invalid: return finish(report: true)
            case .complete(let kind, let bytes):
                switch kind {
                case 0x81:
                    if !deliver(.text(bytes)) { paused = true; return }
                case 0x89: enqueue(0x8a, bytes)
                default: _ = deliver(.pong)
                }
            }
        }
    }

    private func enqueue(_ kind: UInt8, _ bytes: [UInt8]) {
        guard open else { return }
        guard bytes.count <= RelayWire.maximumFrameBytes, output.count < 4 * RelayWire.maximumFrameBytes else {
            return finish(report: true)
        }
        output.append(kind)
        switch bytes.count {
        case 0...125: output.append(0x80 | UInt8(bytes.count))
        case 126...65535: output += [0xfe, UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)]
        default: output += [0xff, 0, 0, 0, 0, 0, 1, 0, 0]
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        output += mask
        for (index, byte) in bytes.enumerated() { output.append(byte ^ mask[index % 4]) }
    }

    private func finish(report: Bool) {
        timer?.cancel()
        timer = nil
        open = false
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        if report { _ = deliver(.closed) }
    }

    func send(_ frame: String) { queue.sync { enqueue(0x81, Array(frame.utf8)) } }
    func ping() { queue.sync { enqueue(0x89, []) } }
    func resume() { queue.sync { paused = false } }
    func close() { queue.sync { finish(report: false) } }
}

/// Even the standard memory vault can materialize temporary copies or
/// sweep them on a wipe. This exercise must have no file backing at all.
private final class NoLoopbackFiles: FileVault {
    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws { throw TestFailure.injected }
    func url(scope: ChatScope, id: String) -> URL? { nil }
    func has(scope: ChatScope, id: String) -> Bool { false }
    func erase(assistant: String, before: Int64?) throws {}
    func settle(scope: ChatScope, id: String) throws { throw TestFailure.injected }
}

/// AppStore requires an update cache. No presentation of update data
/// here, and no preference reads or writes even if it requests a cache.
private final class NoUpdateCache: UserDefaults {
    override func data(forKey key: String) -> Data? { nil }
    override func stringArray(forKey key: String) -> [String]? { nil }
    override func object(forKey key: String) -> Any? { nil }
    override func set(_ value: Any?, forKey key: String) {}
}

/// Passive checks on the one pinned socket and the publishing host.
/// The UI's receipt omits the transport ID, so authenticate the same
/// incoming frames independently with this run's in-memory device key.
/// No frames, offers or keys are copied into the observation history.
private final class RecoveryMonitor: LoopbackMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private let main: LinkPublicKey
    // Only read on the host's synchronous publication callback.
    private let chat: SQLiteChatStore
    private var opened = false
    private var invalid = false
    private var intake = LinkIntake()
    private var states: [String] = []
    private var probes = Set<String>()
    private let disk: MemoryDisk
    private var traffic: RecoveryProgress.Traffic
    private var bootstrap: [ControlType] = [.pairOK, .hello, .reconcile]
    private var progress: RecoveryProgress?
    private var sessions = 0

    init(main: LinkPublicKey, chat: SQLiteChatStore, disk: MemoryDisk, mode: RecoveryProgress.Traffic.Mode) {
        self.main = main
        self.chat = chat
        self.disk = disk
        traffic = RecoveryProgress.Traffic(mode)
    }

    var failed: Bool { lock.withLock { invalid } }

    func firstConnection() -> Bool {
        lock.withLock {
            guard !opened else { invalid = true; return false }
            opened = true
            return true
        }
    }

    /// The queue alone would miss retransmissions of the same item.
    /// Count encrypted durable sends, excluding ephemeral presence/acks
    /// and the relay's deletion protocol. Only the peer sees their bodies.
    func sent(_ text: String) {
        lock.withLock {
            guard let frame = try? ClientFrame(frame: Array(text.utf8)) else { invalid = true; return }
            guard case .publish(let event) = frame, event.kind == GiftWrap.durableKind else { return }
            if traffic.mode == .resend, let progress, progress.queuedCount == 1 {
                guard let bytes = disk.bytes(.app), progress.stillQueued(bytes) else { invalid = true; return }
            }
            if !traffic.sent(event.id, progress: progress) { invalid = true }
        }
    }

    func inspect(_ event: SocketEvent, keys: MemoryKeyStore) {
        guard case .text(let bytes) = event else { return }
        lock.withLock {
            guard !invalid, let frame = try? RelayFrame(frame: bytes) else { invalid = true; return }
            guard case .event(let subscription, let wrap) = frame else { return }
            guard subscription == RelayHub.subscription, let key = keys.current,
                  case .opened(let opened) = intake.take(wrap, recipient: key, now: SystemLinkClock().now(),
                                                         admits: { $0 == main }),
                  case .control(let message) = opened.envelope.body, !message.has("grant")
            else { invalid = true; return }
            let number = opened.envelope.number
            if traffic.mode == .resend {
                guard opened.stored, opened.envelope.generation == nil, opened.envelope.acknowledges == nil,
                      (number == nil) == (opened.envelope.messageID == nil) else { invalid = true; return }
                if let expected = bootstrap.first {
                    guard number == nil, message.type == expected else { invalid = true; return }
                    bootstrap.removeFirst()
                    return
                }
                guard message.type == .state || message.type == .ack || message.has("operation") else {
                    invalid = true
                    return
                }
                if let progress, progress.queuedCount == 1 {
                    guard let bytes = disk.bytes(.app), progress.stillQueued(bytes) else { invalid = true; return }
                }
            }
            if number != nil || message.has("operation") ||
                (message.type == .ack && (traffic.mode == .resend || message.has("seq") ||
                                          message.text("mid")?.hasPrefix("ao.") == true)) {
                guard var current = progress,
                      traffic.receive(opened.envelope, stored: opened.stored, progress: &current)
                else { invalid = true; return }
                progress = current
            } else if message.type == .state {
                guard let id = message.requestID else { invalid = true; return }
                let rounds = progress?.reply == nil ? 1 : 2
                if id.hasPrefix("ad.") {
                    if probes.count >= 2 * rounds || !probes.insert(id).inserted { invalid = true }
                } else if states.count < rounds && !states.contains(id) {
                    states.append(id)
                } else { invalid = true }
            }
        }
    }

    func arm(_ request: WaitingRequest, sessions: Int) -> Bool {
        lock.withLock {
            guard opened, !invalid, progress == nil, traffic.durableSends == traffic.initialSends,
                  request.directory.computer == main,
                  states == [request.read.previous], probes.count == 2 else { return false }
            if traffic.mode == .resend {
                // PairOK opens Link session 1 internally. The host's own
                // begin counter is only a baseline for detecting a restart.
                guard bootstrap.isEmpty, request.access.owner.pairing == 1,
                      request.read.scope.wipe == 0 else { return false }
            }
            self.sessions = sessions
            progress = RecoveryProgress(request)
            return true
        }
    }

    func admit(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access,
               in report: RemoteDesk.Report) -> Bool {
        lock.withLock { !invalid && progress?.admit(intent, using: access, in: report) == true }
    }

    func published(_ update: PhoneHost.Update) {
        guard case .state(let state, let rows) = update else { return }
        lock.withLock {
            guard !invalid, let request = progress?.request else { return }
            if traffic.mode == .resend {
                guard state.counted["refusedShape"] == nil, state.counted["notReconciled"] == nil,
                      state.counted["unknownSender"] == nil, state.custodyRefusals == 0 else {
                    invalid = true
                    return
                }
            }
            guard state.sessions == sessions, state.phase == .paired, state.scope == request.read.scope,
                  state.reconciled, !state.indeterminate, !state.mustErase, state.chatLoaded,
                  state.relaysUp == 1, state.relaysAdopted == 0, state.relays.count == 1,
                  state.relays.first?.connects == 1, state.relays.first?.failures == 0,
                  state.known.isEmpty, rows?.rows.isEmpty != false, state.filesReceiving.isEmpty,
                  state.counted["duplicate"] == nil, state.counted["remoteStateDropped"] == nil,
                  let bytes = disk.bytes(.app), let saved = try? chat.assistantJournal(request.access.owner),
                  progress?.observe(state.remote, stored: state.storedThrough, unanswered: state.unanswered,
                                    bytes: bytes, journal: saved) == true else { invalid = true; return }
        }
    }

    func held(_ report: RemoteDesk.Report) -> Bool {
        lock.withLock { !invalid && traffic.held && progress?.held(report) == true }
    }

    func confirmed(_ report: RemoteDesk.Report) -> Bool {
        lock.withLock {
            !invalid && traffic.complete &&
                states.count == 2 && states.last == report.state?.id && probes.count == 4 &&
                progress?.confirms(report) == true
        }
    }
}

private final class RecoverySocket: RelaySocket {
    let socket: DirectSocket
    let monitor: any LoopbackMonitor

    init(_ socket: DirectSocket, monitor: any LoopbackMonitor) {
        self.socket = socket
        self.monitor = monitor
    }

    func send(_ frame: String) {
        monitor.sent(frame)
        socket.send(frame)
    }

    func ping() { socket.ping() }
    func resume() { socket.resume() }
    func close() { socket.close() }
}

/// Only the keyed exercise supplies this latch. Either monitor or the
/// runner can fail first. Never call XCTest while holding a lock.
private final class KeyedFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var first: StaticString?
    private var reported = false

    func pin(_ stage: StaticString) {
        lock.withLock {
            if first == nil { first = stage }
        }
    }

    @MainActor func report(or fallback: StaticString) {
        let stage: StaticString? = lock.withLock {
            guard !reported else { return nil }
            reported = true
            return first ?? fallback
        }
        if let stage { XCTFail(stage.description) }
    }
}

/// One monitor per socket. The phone's disk is inspected synchronously at
/// publication and send. Only authenticated responses go on to PhoneHost.
/// The CLI independently checks the plaintext inside the outgoing wraps.
private final class WorkMonitor: LoopbackMonitor, @unchecked Sendable {
    enum Write { case create, enroll, question }
    let key: LinkPublicKey
    let relay: RelayAddress
    let pin: WorkPin
    let binding: LinkAssociation?
    let disk: MemoryDisk
    let diagnostic: KeyedFailure?
    private let lock = NSLock()
    private var failure: WorkFailure?
    private var connected = false
    private var device: String?
    private var intake = LinkIntake()
    private var subscribed = false
    private var caughtUp = false
    private var pending = Set<String>()
    private var deletable = Set<String>()
    private var bootstrap: [Int64] = []
    private var publications = Set<String>()
    private var replies = 0
    private var echo: String?
    private var presence = false
    private var cumulative: Int64 = 0
    private var reads: [Int64] = []
    private var expected: Int
    private var round = EarlyRound()
    private var extraPicker: PickerSnapshot?
    private var seen = Set<String>()
    private var owner: AssistantJournal.Owner?
    private var request: WaitingRequest?
    private var basis: ComputerDirectory?
    private var writing: Write?
    private var armedAt: Int64 = 0
    private var sessions: Int?
    private var workPosition: Int64 = 0
    private var queued = false
    private var creation: WorkItem?
    private var creationProof: WorkCreation
    private let repeatChat: SQLiteChatStore?
    private var traffic = KeyedRepeatTraffic()
    private var item: WorkItem?
    private var pinned = false
    private var ended = false

    init(key: LinkPublicKey, relay: RelayAddress, pin: WorkPin, binding: LinkAssociation?, disk: MemoryDisk,
         diagnostic: KeyedFailure?, repeatChat: SQLiteChatStore? = nil) {
        self.key = key
        self.relay = relay
        self.pin = pin
        self.binding = binding
        self.disk = disk
        self.diagnostic = diagnostic
        self.repeatChat = repeatChat
        creationProof = WorkCreation(requiring: repeatChat.map { _ in
            EarlyExchange(main: key, relay: relay.canonical, opened: SystemLinkClock().now().milliseconds)
        })
        expected = binding == nil ? 3 : 2
    }

    var failed: Bool { lock.withLock { failure != nil } }
    var stopped: Bool { lock.withLock { ended && failure == nil } }
    var problem: WorkFailure? { lock.withLock { failure } }

    func acceptanceGap(_ count: Int) -> KeyedDrainWait.Gap? {
        lock.withLock {
            guard failure == nil else { return .unavailable }
            return KeyedDrainWait.Gap.acceptance(pending: !pending.isEmpty, publications: publications.count, accepted: count)
        }
    }

    var repeatDrained: Bool {
        lock.withLock { ended && failure == nil && traffic.matches(first: binding == nil, creation: creationProof) }
    }

    // Each pair of literals is ordered First, Work.
    private func record(_ first: StaticString, _ work: StaticString) {
        diagnostic?.pin(binding == nil ? first : work)
    }

    // Preserve the original error for check(), including decoder failures.
    private func observing<T>(_ first: StaticString, _ work: StaticString, _ body: () throws -> T) rethrows -> T {
        do { return try body() }
        catch {
            record(first, work)
            throw error
        }
    }

    private func check(_ body: () throws -> Void) -> Bool {
        lock.withLock {
            guard failure == nil else { return false }
            guard !ended else {
                record("Keyed stage 200", "Keyed stage 300")
                failure = .connection
                return false
            }
            do { try body(); return true }
            catch { failure = error as? WorkFailure ?? .evidence; return false }
        }
    }

    func firstConnection() -> Bool {
        check {
            guard !connected else {
                record("Keyed stage 201", "Keyed stage 301")
                throw WorkFailure.connection
            }
            connected = true
        }
    }

    private func startRead(_ count: Int) {
        seen.formUnion(round.ids)
        round = EarlyRound()
        expected = count
        reads = []
    }

    private func reading(_ report: RemoteDesk.Report) -> Bool {
        readingGap(report) == nil
    }

    private func readingGap(_ report: RemoteDesk.Report) -> KeyedDrainWait.Gap? {
        guard caughtUp else { return .caughtUp }
        guard replies == 3 else { return .replies }
        guard reads.count == expected else { return .reads }
        guard !report.asking else { return .asking }
        guard !report.operations.refreshing else { return .refreshing }
        guard report.operations.access?.owner.scope == report.scope else { return .accessScope }
        guard report.scope?.device == device else { return .readDevice }
        guard report.scope?.assistant == key.hex else { return .readAssistant }
        guard report.operations.access?.owner.pairing == 1 else { return .epoch }
        guard report.scope?.wipe == 0 else { return .readWipe }
        if binding != nil {
            return KeyedDrainWait.Gap.workReading(report, since: item?.replyAt ?? bootstrap[0],
                                                 state: round.state, picker: extraPicker)
        }
        guard round.ids.count == expected else { return .roundCount }
        guard report.operations.directory == round.directory else { return .directory }
        guard report.operations.picker?.json == round.picker?.json else { return .pickerMatch }
        guard (expected == 3 ? round.state == report.state : round.state == nil) else { return .stateMatch }
        return nil
    }

    func reportGap(_ report: RemoteDesk.Report) -> KeyedDrainWait.Gap? {
        lock.withLock {
            guard failure == nil else { return .unavailable }
            return readingGap(report)
        }
    }

    func arm(_ write: Write, report: RemoteDesk.Report, proposed: WaitingRequest? = nil,
             intent: AssistantDesk.Intent? = nil) -> Bool {
        check {
            guard writing == nil, item == nil, reading(report), let access = report.operations.access,
                  let bytes = disk.bytes(.app) else {
                record("Keyed stage 280", "Keyed stage 380")
                throw WorkFailure.submission
            }
            var have: Int64 = 0
            switch write {
            case .create:
                guard binding == nil, request == nil, let proposed, proposed.before == report,
                      proposed.directory.computer == key else {
                    record("Keyed stage 281", "Keyed stage 381")
                    throw WorkFailure.submission
                }
                try observing("Keyed stage 290", "Keyed stage 390") {
                    try creationProof.arm(proposed, intent: intent, access: access, report: report,
                                          device: device, sessions: sessions, bytes: bytes)
                }
                request = proposed
            case .enroll:
                guard creationProof.complete, let request, let result = creation?.result, result == report.operations.receipt,
                      creation?.acknowledged == true, cumulative == 1, owner == access.owner,
                      let directory = report.operations.directory,
                      WorkRoster(request: request, created: result).accepts(directory) else {
                    record("Keyed stage 282", "Keyed stage 382")
                    throw WorkFailure.discovery
                }
                basis = directory
                have = 1
            case .question:
                guard let binding, binding.device.hex == device, binding.target.key == key else {
                    record("Keyed stage 283", "Keyed stage 383")
                    throw WorkFailure.chat
                }
            }
            guard WorkItem.document(bytes, owner: access.owner, relay: relay, name: binding == nil ? "First" : "Work",
                                    next: have + 1, have: have, count: 0) != nil else {
                record("Keyed stage 284", "Keyed stage 384")
                throw WorkFailure.queue
            }
            owner = access.owner
            writing = write
            queued = false
            armedAt = SystemLinkClock().now().milliseconds
        }
    }

    func refresh(_ report: RemoteDesk.Report, keyed: Bool) -> Bool {
        check {
            guard let request, let result = creation?.result, result == report.operations.receipt,
                  report.operations.access?.owner == owner, writing == nil, binding == nil else {
                record("Keyed stage 285", "Keyed stage 385")
                throw WorkFailure.discovery
            }
            if keyed {
                guard pinned, item?.result != nil, item?.result == item?.grant,
                      report.operations.enrollmentResult == item?.result else {
                    record("Keyed stage 286", "Keyed stage 386")
                    throw WorkFailure.reservation
                }
            } else {
                guard item == nil, reading(report), let directory = report.operations.directory,
                      request.rediscovered(directory, result: result) else {
                    record("Keyed stage 287", "Keyed stage 387")
                    throw WorkFailure.discovery
                }
                try observing("Keyed stage 291", "Keyed stage 391") {
                    try creationProof.refreshOff(report, creation: creation, cumulative: cumulative)
                }
            }
            startRead(2)
        }
    }

    func reservation(_ key: LinkPublicKey, report: RemoteDesk.Report) -> LinkAssociation? {
        lock.withLock {
            guard failure == nil, !pinned, let item, let association = item.association(at: SystemLinkClock().now()),
                  association.mainPhone.hex == device, association.target.key == key,
                  report.operations.access?.owner == owner, report.operations.directory == basis,
                  report.operations.receipt == creation?.result, report.operations.enrolling == creation?.result?.target,
                  report.operations.enrollmentResult == item.result else { return nil }
            return association
        }
    }

    private func durable(_ wrap: String, at now: Int64) throws {
        let extra = bootstrap.count == 3 && reads.count == expected && writing == nil
        if !creationProof.complete || extra {
            try observing(extra ? "Keyed stage 215" : "Keyed stage 292", "Keyed stage 315") {
                let saved = try creationProof.owner.map { owner in
                    guard let repeatChat else { throw WorkFailure.queue }
                    return try repeatChat.assistantJournal(owner)
                }
                try creationProof.sent(wrap, recipient: key, at: now, bytes: disk.bytes(.app),
                                       journal: saved, extra: extra, creation: creation)
            }
            if extra { return }
        }
        if bootstrap.count < 3 {
            guard bootstrap.count == replies else {
                record("Keyed stage 213", "Keyed stage 313")
                throw WorkFailure.connection
            }
            bootstrap.append(now)
            return
        }
        guard replies >= 2 else {
            record("Keyed stage 214", "Keyed stage 314")
            throw WorkFailure.connection
        }
        if reads.count < expected {
            reads.append(now)
            return
        }
        guard let writing, queued, let owner, let bytes = disk.bytes(.app) else {
            record("Keyed stage 215", "Keyed stage 315")
            throw WorkFailure.queue
        }
        let sent = try observing("Keyed stage 216", "Keyed stage 316") {
            try WorkItem(bytes: bytes, owner: owner, relay: relay, number: writing == .enroll ? 2 : 1,
                         since: armedAt, now: now, chat: writing == .question)
        }
        switch writing {
        case .create:
            guard let request, try observing("Keyed stage 217", "Keyed stage 317", {
                try sent.command == request.operation.request(id: sent.id, pairing: owner.pairing)
            })
            else {
                record("Keyed stage 218", "Keyed stage 318")
                throw WorkFailure.submission
            }
            creation = sent
        case .enroll:
            guard let request, let creation, let result = creation.result, let basis,
                  sent.enrolling(WorkRoster(request: request, created: result), in: basis, after: creation)
            else {
                record("Keyed stage 219", "Keyed stage 319")
                throw WorkFailure.submission
            }
            item = sent
        case .question: item = sent
        }
        self.writing = nil
    }

    func sent(_ text: String) {
        _ = check {
            guard let device else {
                record("Keyed stage 202", "Keyed stage 302")
                throw WorkFailure.connection
            }
            let frame = try observing("Keyed stage 203", "Keyed stage 303") { try ClientFrame(frame: Array(text.utf8)) }
            if !subscribed {
                let filter = RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [device])
                guard frame == .request(subscription: RelayHub.subscription, filters: [filter]) else {
                    record("Keyed stage 204", "Keyed stage 304")
                    throw WorkFailure.connection
                }
                subscribed = true
                return
            }
            guard case .publish(let event) = frame else {
                record("Keyed stage 205", "Keyed stage 305")
                throw WorkFailure.connection
            }
            guard publications.insert(event.id).inserted, pending.insert(event.id).inserted else {
                record("Keyed stage 206", "Keyed stage 306")
                throw WorkFailure.connection
            }
            guard (try? event.verify()) != nil else {
                record("Keyed stage 207", "Keyed stage 307")
                throw WorkFailure.connection
            }
            if event.kind == Deletion.kind {
                let ids = event.tagValues("e")
                guard event.pubkey == device, event.content.isEmpty, !ids.isEmpty,
                      event.tags == ids.map({ ["e", $0] }) + [["k", String(GiftWrap.durableKind)]],
                      ids.allSatisfy({ deletable.remove($0) != nil }) else {
                    record("Keyed stage 208", "Keyed stage 308")
                    throw WorkFailure.drain
                }
                return
            }
            let recipient = ["p", key.hex]
            if event.kind == GiftWrap.ephemeralKind {
                guard event.tags == [recipient], replies >= 2 else {
                    record("Keyed stage 209", "Keyed stage 309")
                    throw WorkFailure.connection
                }
                traffic.ephemeralSent += 1
                if !presence { presence = true; return }
                guard let have = LinkFileProbe.read(disk.load(.app))?.have, have == cumulative + 1,
                      have <= (binding == nil ? 2 : 1) else {
                    record("Keyed stage 210", "Keyed stage 310")
                    throw WorkFailure.drain
                }
                cumulative = have
                return
            }
            let now = SystemLinkClock().now()
            guard event.kind == GiftWrap.durableKind,
                  let expiration = try observing("Keyed stage 211", "Keyed stage 311", {
                      try Expiration.value(in: event.tags)
                  }),
                  expiration > now.seconds, event.tags == [recipient, Expiration.tag(at: expiration)] else {
                record("Keyed stage 212", "Keyed stage 312")
                throw WorkFailure.connection
            }
            try durable(event.id, at: now.milliseconds)
            traffic.sent += 1
        }
    }

    private func receive(_ input: LinkIntake.Opened, device: String, now: LinkTime) throws {
        let frame = input.envelope
        let at = frame.sentAt.milliseconds
        guard input.signer == key else {
            record("Keyed stage 233", "Keyed stage 333")
            throw WorkFailure.connection
        }
        guard at <= now.milliseconds else {
            record("Keyed stage 234", "Keyed stage 334")
            throw WorkFailure.connection
        }
        if !creationProof.complete {
            let progress = try observing("Keyed stage 293", "Keyed stage 393") {
                try creationProof.receive(frame, stored: input.stored, signer: input.signer, device: device,
                                          now: now.milliseconds, bytes: disk.bytes(.app))
            }
            if progress { return }
        }
        if replies == 3 {
            if case .control(let message) = frame.body, message.type == .state, !message.has("grant") {
                let index = round.ids.count + (expected == 2 && extraPicker != nil ? 1 : 0)
                guard index < reads.count, at >= reads[0] else {
                    record("Keyed stage 242", "Keyed stage 342")
                    throw WorkFailure.discovery
                }
                guard input.stored, frame.number == nil, frame.messageID == nil,
                      frame.generation == nil, frame.acknowledges == nil else {
                    record("Keyed stage 243", "Keyed stage 343")
                    throw WorkFailure.discovery
                }
                guard frame.role == nil, frame.originDevice == nil else {
                    record("Keyed stage 244", "Keyed stage 344")
                    throw WorkFailure.discovery
                }
                guard let id = message.requestID else {
                    record("Keyed stage 245", "Keyed stage 345")
                    throw WorkFailure.discovery
                }
                if let binding, id.hasPrefix("ad.") {
                    do {
                        guard extraPicker == nil, let uuid = UUID(uuidString: String(id.dropFirst(3))),
                              id == "ad." + uuid.uuidString,
                              let picker = try AssistantDiscovery.snapshot(in: message,
                                  for: AssistantDiscovery.pickerRequest(id: id), assistant: key,
                                  computerKey: binding.computer, target: binding.target),
                              try picker.json == WaitingRequest.picker(binding.computer, binding.target).json
                        else { throw WorkFailure.discovery }
                        extraPicker = picker
                    } catch {
                        diagnostic?.pin("Keyed stage 346")
                        throw error
                    }
                } else {
                    guard expected == 3 || id.hasPrefix("ad.") == (binding == nil) else {
                        record("Keyed stage 247", "Keyed stage 347")
                        throw WorkFailure.discovery
                    }
                    do {
                        try round.take(message, main: key, excluding: seen)
                    } catch {
                        if id.hasPrefix("ad.") {
                            record("Keyed stage 248", "Keyed stage 348")
                        } else {
                            record("Keyed stage 254", "Keyed stage 354")
                        }
                        throw error
                    }
                }
                return
            }
            if item != nil {
                _ = try observing("Keyed stage 249", "Keyed stage 349") {
                    try item?.receive(frame, stored: input.stored, signer: input.signer, device: device, pin: pin, now: now)
                }
                if let mid = item?.replyID, mid == creation?.replyID {
                    record("Keyed stage 250", "Keyed stage 350")
                    throw WorkFailure.evidence
                }
                // PhoneHost asks for ordinary state again on an assistant text.
                // The original picker remains bound to this same Work chat.
                if binding != nil, frame.number == 1 { startRead(1) }
            } else {
                guard var current = creation else {
                    record("Keyed stage 251", "Keyed stage 351")
                    throw WorkFailure.evidence
                }
                let pending = current.result == nil
                try observing("Keyed stage 252", "Keyed stage 352") {
                    try current.receive(frame, stored: input.stored, signer: input.signer, device: device, pin: pin, now: now)
                }
                if pending, let result = current.result {
                    guard request?.applied(result) == true else {
                        record("Keyed stage 253", "Keyed stage 353")
                        throw WorkFailure.evidence
                    }
                    startRead(3)
                }
                creation = current
            }
            return
        }
        guard replies < bootstrap.count, at >= bootstrap[replies] else {
            record("Keyed stage 235", "Keyed stage 335")
            throw WorkFailure.connection
        }
        guard input.stored, frame.number == nil,
              frame.messageID == nil, frame.generation == nil, frame.acknowledges == nil else {
            record("Keyed stage 236", "Keyed stage 336")
            throw WorkFailure.connection
        }
        guard frame.role == nil, frame.originDevice == nil else {
            record("Keyed stage 237", "Keyed stage 337")
            throw WorkFailure.connection
        }
        guard case .control(let message) = frame.body, message.number("wipe") == 0 else {
            record("Keyed stage 238", "Keyed stage 338")
            throw WorkFailure.connection
        }
        switch replies {
        case 0:
            guard message.type == .pairOK, message.number("pairing") == 1 else {
                record("Keyed stage 239", "Keyed stage 339")
                throw WorkFailure.connection
            }
        case 1:
            guard message.type == .hello, let nonce = message.text("echo"), message.number("pairing") == 1,
                  ["floor", "cutoff", "high", "accepted"].allSatisfy({ message.number($0) == 0 })
            else {
                record("Keyed stage 240", "Keyed stage 340")
                throw WorkFailure.connection
            }
            echo = nonce
        default:
            guard message.type == .reconcile, message.text("echo") == echo, message.number("have") == 0 else {
                record("Keyed stage 241", "Keyed stage 341")
                throw WorkFailure.connection
            }
        }
        replies += 1
    }

    func inspect(_ event: SocketEvent, keys: MemoryKeyStore) {
        _ = check {
            guard connected, let secret = keys.current else {
                record("Keyed stage 220", "Keyed stage 320")
                throw WorkFailure.connection
            }
            if case .opened = event {
                guard device == nil, binding == nil || secret.publicKey == binding?.device else {
                    record("Keyed stage 221", "Keyed stage 321")
                    throw WorkFailure.connection
                }
                device = secret.publicKey.hex
                return
            }
            guard let device, secret.publicKey.hex == device else {
                record("Keyed stage 222", "Keyed stage 322")
                throw WorkFailure.connection
            }
            guard subscribed else {
                record("Keyed stage 223", "Keyed stage 323")
                throw WorkFailure.connection
            }
            if case .pong = event { return }
            guard case .text(let bytes) = event else {
                record("Keyed stage 224", "Keyed stage 324")
                throw WorkFailure.connection
            }
            let frame = try observing("Keyed stage 225", "Keyed stage 325") { try RelayFrame(frame: bytes) }
            switch frame {
            case .endOfStored(let subscription):
                guard subscription == RelayHub.subscription, !caughtUp else {
                    record("Keyed stage 226", "Keyed stage 326")
                    throw WorkFailure.connection
                }
                caughtUp = true
            case .ok(let id, let accepted, _):
                guard accepted else {
                    record("Keyed stage 227", "Keyed stage 327")
                    throw WorkFailure.connection
                }
                guard pending.remove(id) != nil else {
                    record("Keyed stage 228", "Keyed stage 328")
                    throw WorkFailure.connection
                }
                creationProof.accepted(id)
            case .event(let subscription, let wrap):
                let now = SystemLinkClock().now()
                let signer = key
                guard subscription == RelayHub.subscription else {
                    record("Keyed stage 229", "Keyed stage 329")
                    throw WorkFailure.connection
                }
                guard case .opened(let input) = intake.take(wrap, recipient: secret, now: now, admits: { $0 == signer }) else {
                    record("Keyed stage 230", "Keyed stage 330")
                    throw WorkFailure.connection
                }
                guard !input.stored || deletable.insert(input.wrapID).inserted else {
                    record("Keyed stage 231", "Keyed stage 331")
                    throw WorkFailure.connection
                }
                try receive(input, device: device, now: now)
                if input.stored { traffic.received += 1 } else { traffic.ephemeralReceived += 1 }
            default:
                record("Keyed stage 232", "Keyed stage 332")
                throw WorkFailure.connection
            }
        }
    }

    func published(_ update: PhoneHost.Update) {
        _ = check {
            switch update {
            case .problem:
                record("Keyed stage 260", "Keyed stage 360")
                throw WorkFailure.connection
            case .ended: ended = true
            case .state(let state, let chat):
                // pairOK opens the first session inside PhoneLink. The host
                // counts its own begin() calls separately from the disk epoch.
                if sessions == nil, state.reconciled { sessions = state.sessions }
                guard !state.indeterminate, !state.mustErase, state.known.isEmpty else {
                    record("Keyed stage 261", "Keyed stage 361")
                    throw WorkFailure.connection
                }
                guard sessions == nil || (state.reconciled && state.sessions == sessions) else {
                    record("Keyed stage 262", "Keyed stage 362")
                    throw WorkFailure.connection
                }
                guard state.relaysAdopted == 0, state.unsettledDeletions.isEmpty, state.removedWhilePairing == nil else {
                    record("Keyed stage 263", "Keyed stage 363")
                    throw WorkFailure.connection
                }
                guard state.counted.keys.allSatisfy({ $0 == "presenceSaid" }) else {
                    if state.counted["remoteStateDropped"] != nil {
                        record("Keyed stage 278", "Keyed stage 378")
                    } else {
                        record("Keyed stage 264", "Keyed stage 364")
                    }
                    throw WorkFailure.connection
                }
                guard state.custodyRefusals == 0,
                      state.filesReceiving.isEmpty, state.filesUnsaved.isEmpty, state.filesSettled == 0,
                      (0...1).contains(state.unanswered) else {
                    record("Keyed stage 265", "Keyed stage 365")
                    throw WorkFailure.connection
                }
                if let rows = chat?.rows, !rows.isEmpty {
                    guard binding != nil, writing == .question || item != nil, rows.count <= 2,
                          rows.allSatisfy({ $0.scope == owner?.scope && $0.kind == .text }),
                          rows.first?.direction == .outgoing, rows.first?.text == WorkItem.question,
                          rows.count == 1 || (rows.last?.direction == .incoming && rows.last?.number == 1 &&
                              rows.last?.text == WorkItem.answer && rows.last?.itemID == item?.replyID)
                    else {
                        record("Keyed stage 266", "Keyed stage 366")
                        throw WorkFailure.chat
                    }
                    workPosition = Int64(rows.count - 1)
                }
                guard let owner else { return }
                if !creationProof.complete {
                    try observing("Keyed stage 294", "Keyed stage 394") {
                        guard let repeatChat, let bytes = disk.bytes(.app) else { throw WorkFailure.queue }
                        try creationProof.publish(state, bytes: bytes, journal: repeatChat.assistantJournal(owner),
                                                  now: SystemLinkClock().now().milliseconds)
                    }
                }
                let desk = state.remote.operations
                let mainPosition: Int64 = pinned || desk.enrollmentResult != nil ? 2 : (desk.receipt == nil ? 0 : 1)
                guard state.scope == owner.scope else {
                    record("Keyed stage 267", "Keyed stage 367")
                    throw WorkFailure.connection
                }
                guard state.remote.scope == state.scope, desk.access?.owner == owner else {
                    record("Keyed stage 268", "Keyed stage 368")
                    throw WorkFailure.connection
                }
                guard state.phase == .paired, state.reconciled, state.relaysUp == 1 else {
                    record("Keyed stage 269", "Keyed stage 369")
                    throw WorkFailure.connection
                }
                guard state.device == device, state.assistant == key.hex else {
                    record("Keyed stage 270", "Keyed stage 370")
                    throw WorkFailure.connection
                }
                guard state.chatLoaded else {
                    record("Keyed stage 279", "Keyed stage 379")
                    throw WorkFailure.connection
                }
                guard state.storedThrough == (binding == nil ? mainPosition : workPosition)
                else {
                    record("Keyed stage 271", "Keyed stage 371")
                    throw WorkFailure.connection
                }
                if let writing, state.unanswered == 1 {
                    switch writing {
                    case .create:
                        guard let request, desk.pending?.json == request.operation.json, desk.access == request.access,
                              let bytes = disk.bytes(.app), WaitingRequest.queued(bytes, operation: request.operation, owner: owner)
                        else {
                            record("Keyed stage 272", "Keyed stage 372")
                            throw WorkFailure.queue
                        }
                    case .enroll:
                        guard let basis, desk.directory == basis, desk.enrolling == creation?.result?.target,
                              desk.receipt == creation?.result else {
                            record("Keyed stage 273", "Keyed stage 373")
                            throw WorkFailure.queue
                        }
                    case .question:
                        guard chat?.rows.first?.text == WorkItem.question || queued else {
                            record("Keyed stage 274", "Keyed stage 374")
                            throw WorkFailure.chat
                        }
                    }
                    queued = true
                }
                if let receipt = desk.receipt, receipt != creation?.result {
                    record("Keyed stage 275", "Keyed stage 375")
                    throw WorkFailure.evidence
                }
                if let result = desk.enrollmentResult {
                    guard result == item?.result else {
                        record("Keyed stage 276", "Keyed stage 376")
                        throw WorkFailure.evidence
                    }
                    if desk.directory == nil, desk.enrolling == nil {
                        guard result == item?.grant else {
                            record("Keyed stage 277", "Keyed stage 377")
                            throw WorkFailure.evidence
                        }
                        pinned = true
                    }
                }
            }
        }
    }

    func drained(rows: [ChatRow], sent: UUID?) -> Bool {
        drainGap(rows: rows, sent: sent) == nil
    }

    func drainGap(rows: [ChatRow], sent: UUID?) -> KeyedDrainWait.Gap? {
        lock.withLock {
            guard failure == nil else { return .unavailable }
            guard creationProof.complete else { return .creation }
            if let gap = KeyedDrainWait.Gap.delivery(
                pending: !pending.isEmpty, deletable: !deletable.isEmpty, presence: presence, number: item?.number,
                acknowledged: item?.acknowledged == true, replied: item?.replyID != nil,
                cumulative: cumulative, writing: writing != nil
            ) { return gap }
            guard let item else { return .item }
            if let sent {
                guard binding != nil else { return .binding }
                return item.matches(rows, sent: sent) ? nil : .chatProof
            }
            guard binding == nil else { return .binding }
            guard pinned else { return .pinned }
            guard rows.isEmpty else { return .rows }
            guard creation?.acknowledged == true else { return .creationAck }
            guard item.result != nil else { return .result }
            return item.grant == item.result ? nil : .grant
        }
    }
}

/// Keep the older adapter's scanner and ticket, but give each slot a real
/// enrollment front. Only the reserved slot has a chat submission path.
private final class WorkEndpoint: AssistantEnrollmentEndpoint, EnrollmentPeer {
    let slot: LinkSlot
    let base: LoopbackEndpoint
    let monitor: WorkMonitor
    let sockets: PinnedSockets
    let keys: MemoryKeyStore
    let chat: SQLiteChatStore
    var front: ChatFront { base.front }
    var creation: WaitingRequest?
    var refreshOff = false
    private(set) var submitted = false
    private(set) var refreshed = false
    private(set) var sent: UUID?
    private(set) var reads = 0
    private var refused = false
    var failed: Bool { refused || base.failed || sockets.rejected || monitor.failed }

    init(_ offer: LoopbackOffer, pin: WorkPin, binding: LinkAssociation? = nil,
         diagnostic: KeyedFailure?, signal: AsyncStream<Void>.Continuation, requireRepeat: Bool = false) throws {
        guard let memory = URL(string: "%3Amemory%3A"), memory.path == ":memory:" else {
            diagnostic?.pin(binding == nil ? "Keyed stage 140" : "Keyed stage 141")
            throw WorkFailure.connection
        }
        let disk = MemoryDisk()
        let files = MemoryLinkStorage(disk: disk)
        let keys = MemoryKeyStore()
        let slot: LinkSlot
        let monitor: WorkMonitor
        let chat: SQLiteChatStore
        if let binding {
            guard !requireRepeat, binding.computer == offer.main, let key = binding.target.key else {
                diagnostic?.pin("Keyed stage 142")
                throw WorkFailure.reservation
            }
            slot = .additional(key)
            var link = PhoneLink(device: key, storage: files)
            link.start()
            guard !link.forget(now: SystemLinkClock().now()).isEmpty else {
                diagnostic?.pin("Keyed stage 143")
                throw WorkFailure.reservation
            }
            chat = SQLiteChatStore(url: memory, slot: slot, preparing: true)
            monitor = WorkMonitor(key: key, relay: pin.relay, pin: pin, binding: binding, disk: disk, diagnostic: diagnostic)
        } else {
            slot = .legacy
            chat = SQLiteChatStore(url: memory, slot: slot, preparing: true)
            monitor = WorkMonitor(key: offer.main, relay: offer.relay, pin: pin, binding: nil, disk: disk,
                                  diagnostic: diagnostic, repeatChat: requireRepeat ? chat : nil)
        }
        let dial: @Sendable (UInt16, @escaping PinnedSockets.Delivery) -> RelaySocket = { port, deliver in
            guard monitor.firstConnection() else { return NullRelaySocket() }
            let socket = DirectSocket(port: port) { event in
                defer { signal.yield(()) }
                monitor.inspect(event, keys: keys)
                guard !monitor.failed else { return false }
                return deliver(event)
            }
            return RecoverySocket(socket, monitor: monitor)
        }
        let sockets = binding == nil ? PinnedSockets(offer, dial: dial) : PinnedSockets(work: pin, dial: dial)
        var config = PhoneHost.Configuration()
        config.slot = slot
        config.assistantDiscovery = true
        config.files = FileConfiguration(blossom: BlossomClient(endpoint: { _ in nil }),
                                         hosts: [], vault: NoLoopbackFiles())
        let front = ChatFront(hop: { action in
            DispatchQueue.main.async {
                action()
                signal.yield(())
            }
        }) { report in
            PhoneHost(keys: keys, storage: files, chat: chat, factory: sockets, configuration: config) { update in
                monitor.published(update)
                report(update)
            }
        }
        self.slot = slot
        self.keys = keys
        self.monitor = monitor
        self.sockets = sockets
        self.chat = chat
        base = LoopbackEndpoint(front: front)
        front.onHost { host in
            await host.start()
            await host.inFront()
            // Join the default ChatFront FIFO before the first-key drain.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
        }
    }

    var onChange: (() -> Void)? {
        get { base.onChange }
        set { base.onChange = newValue }
    }
    var stateKnown: Bool { base.stateKnown }
    var assistants: [Assistant] { base.assistants }
    var pairing: PairingWait? { base.pairing }
    var pairingRemoved: String? { base.pairingRemoved }
    func pairingID(for id: String) -> String? { base.pairingID(for: id) }
    func chatID(for id: String) -> String? { base.chatID(for: id) }
    func composerGeneration(for id: String) -> Int { base.composerGeneration(for: id) }
    func assistantOperations(for id: String) -> AssistantDesk.Report? { base.assistantOperations(for: id) }
    func remote(for id: String) -> RemoteView? {
        guard pairingID(for: id) != nil, let report = front.remote else { return nil }
        return RemoteMapping.view(report)
    }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        guard slot == .legacy, base.scans == 0 else {
            monitor.diagnostic?.pin("Keyed stage 144")
            refused = true
            return completion(.withdrawn)
        }
        base.pair(code: code, completion: completion)
    }
    func cancelPairing() { base.cancelPairing() }

    @MainActor var enrollmentFront: ChatFront? { front.ended ? nil : front }
    @MainActor var enrollmentLive: Bool {
        let state = front.snapshot
        guard let scope = front.scope else { return false }
        return !failed && stateKnown && state.phase == .paired && state.reconciled && state.relaysUp == 1 &&
            state.device == scope.device && state.assistant == scope.assistant && !state.mustErase &&
            state.unsettledDeletions.isEmpty
    }
    @MainActor var enrollmentVacant: Bool {
        let state = front.snapshot
        return !failed && stateKnown && state.phase == .unpaired && !state.mustErase && state.known.isEmpty &&
            state.unsettledDeletions.isEmpty && state.removedWhilePairing == nil
    }
    @MainActor var pendingEnrollmentDevice: String? {
        guard stateKnown, front.snapshot.phase == .pairing, front.snapshot.assistant == slot.assistant?.hex else { return nil }
        return front.snapshot.device
    }
    @MainActor func withdrawEnrollment(device: String) {
        monitor.diagnostic?.pin("Keyed stage 145")
        refused = true
        if pendingEnrollmentDevice == device { front.onHost { host in await host.giveUp(device: device) } }
    }
    @MainActor func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                             to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        monitor.diagnostic?.pin("Keyed stage 146")
        refused = true
        return false
    }

    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard slot == .legacy, !Task.isCancelled, enrollmentLive, let report = front.remote,
              report.operations.access == access, base.ticket?.device == access.owner.scope.device,
              base.ticket?.isRevoked == false, let creation else {
            monitor.diagnostic?.pin("Keyed stage 147")
            refused = true
            return false
        }
        switch intent {
        case .submit:
            guard !submitted, creation.accepts(intent, using: access, in: report),
                  monitor.arm(.create, report: report, proposed: creation, intent: intent) else {
                monitor.diagnostic?.pin("Keyed stage 148")
                refused = true
                return false
            }
            submitted = true
        case .refresh:
            guard submitted, !refreshed, monitor.refresh(report, keyed: !refreshOff) else {
                monitor.diagnostic?.pin("Keyed stage 149")
                refused = true
                return false
            }
            if refreshOff { refreshOff = false } else { refreshed = true }
        default:
            monitor.diagnostic?.pin("Keyed stage 150")
            refused = true
            return false
        }
        guard await front.assistantIntent(intent, using: access) else {
            monitor.diagnostic?.pin("Keyed stage 151")
            refused = true
            return false
        }
        return true
    }

    func markRead(assistantID id: String) {
        guard front.scope?.assistant == id, pairingID(for: id) != nil else {
            monitor.diagnostic?.pin(slot == .legacy ? "Keyed stage 152" : "Keyed stage 153")
            refused = true
            return
        }
        reads += 1
        front.view(assistant: nil)
    }

    func send(_ draft: Draft, to id: String) {
        guard let key = slot.assistant, key.hex == id, reads == 1, sent == nil, !failed,
              draft.text == WorkItem.question, pairingID(for: id) == monitor.binding?.device.hex,
              let report = front.remote, monitor.arm(.question, report: report),
              let local = front.send(draft.text) else {
            monitor.diagnostic?.pin("Keyed stage 154")
            refused = true
            return
        }
        sent = local
    }

    func messages(for id: String) -> [ChatMessage] {
        front.display(for: id).live.compactMap { row in
            guard row.scope == front.scope, row.scope.assistant == id,
                  let uuid = UUID(uuidString: row.localID) else {
                monitor.diagnostic?.pin("Keyed stage 155")
                refused = true
                return nil
            }
            return ChatMessage(id: uuid, row.direction == .outgoing ? .user : .assistant,
                               at: Date(timeIntervalSince1970: Double(row.sentAt) / 1000), row.text)
        }
    }

    @MainActor func settled(_ target: AssistantTarget, through number: Int64) -> Bool {
        settlementGap(target, through: number) == nil
    }

    @MainActor func settlementGap(_ target: AssistantTarget, through number: Int64) -> KeyedDrainWait.Gap? {
        let state = front.snapshot
        guard enrollmentLive else { return .live }
        guard let scope = front.scope else { return .scope }
        guard let report = front.remote else { return .report }
        guard report.scope == scope else { return .reportScope }
        guard target.assistant == monitor.key.hex else { return .assistant }
        guard target.chat == ChatFront.identity(scope) else { return .chat }
        guard target.pairing == scope.device else { return .device }
        guard keys.current?.publicKey.hex == scope.device else { return .key }
        guard keys.saves == 1 else { return .saves }
        guard scope.wipe == 0 else { return .wipe }
        guard let owner = report.operations.access?.owner else { return .owner }
        guard owner.scope == scope else { return .ownerScope }
        if let gap = monitor.reportGap(report) { return gap }
        guard state.assistantName == (slot == .legacy ? "First" : "Work") else { return .label }
        guard state.presenceSaid == "active" else { return .active }
        guard state.chatLoaded else { return .chatLoaded }
        guard state.relays.count == 1 else { return .relayCount }
        guard let line = state.relays.first else { return .relay }
        guard line.address == monitor.relay.canonical else { return .address }
        guard line.up else { return .up }
        guard line.connects == 1 else { return .connects }
        guard line.failures == 0 else { return .failures }
        guard line.refused == 0 else { return .refused }
        if let gap = monitor.acceptanceGap(line.accepted) { return gap }
        guard state.storedThrough == number else { return .stored }
        guard state.unanswered == 0 else { return .unanswered }
        guard state.waitingPublishes == 0 else { return .publishes }
        guard report.operations.pending == nil else { return .operation }
        guard !report.operations.retryable else { return .retryable }
        guard WaitingRequest.isolated(report) else { return .isolated }
        guard front.heldCount == 0 else { return .held }
        guard front.sendsInFlight == 0 else { return .sending }
        guard let bytes = monitor.disk.bytes(.app) else { return .bytes }
        guard WorkItem.document(bytes, owner: owner, relay: monitor.relay, name: state.assistantName,
                                next: number + 1, have: number, count: 0) != nil else { return .document }
        return nil
    }
}

extension WorkEndpoint {
    var notice: String? { nil }
    func dismissNotice() {}
    func dismissPairingRemoved() {}
    func composer(for id: String) -> ComposerState { ComposerState() }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func forget(assistantID: String, pairing: String?) { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func compose(_ text: String, for id: String) { XCTFail() }
    func record(_ on: Bool, for id: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) { XCTFail() }
    func attach(_ file: PickedFile, for id: String) { XCTFail() }
    func detach(_ fileID: UUID, for id: String) { XCTFail() }
    func sendComposed(to id: String, compressTooLarge: Bool) { XCTFail() }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) { XCTFail() }
    func retry(_ messageID: UUID, assistantID: String) { XCTFail() }
    func stop(assistantID: String) { XCTFail() }
    func perform(_ action: AssistantAction, assistantID: String) { XCTFail() }
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail() }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { XCTFail(); return URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
}

/// The scanner uses its real host ticket. Each creation scenario arms one
/// create. There is no enrollment, settings, push or chat submission path.
private final class LoopbackEndpoint: AssistantLink {
    let front: ChatFront
    let gate = ScannerConsent()
    private(set) var scans = 0
    private(set) var ticket: PairingTicket?
    private(set) var failed = false
    var request: DeclineRequest?
    private var submitted = false
    private var admitted = false
    private var progress = DeclineRequest.Progress()
    private var waiting: WaitingProgress?
    var early: EarlyMonitor?
    var recovery: RecoveryMonitor?
    var allowLookup = false
    private(set) var admissions = 0
    private var sessions = 0
    var onChange: (() -> Void)?

    init(front: ChatFront) {
        self.front = front
        front.onChange = { [weak self] in self?.changed() }
        front.onProblem = { [weak self] _ in self?.failed = true }
    }

    private func changed() {
        if waiting != nil, !front.ended, !observeWaiting() { failed = true }
        if let request, submitted, let report = front.remote {
            if !progress.observe(report, for: request) || !front.rows.isEmpty { failed = true }
        }
        onChange?()
    }

    func confirmed(_ report: RemoteDesk.Report) -> Bool {
        guard admitted, !failed, let request else { return false }
        return progress.confirms(request, in: report)
    }

    func arm(_ pending: WaitingRequest) {
        guard request == nil, waiting == nil, !submitted else { failed = true; return }
        sessions = front.snapshot.sessions
        waiting = WaitingProgress(pending)
    }

    private func observeWaiting() -> Bool {
        let state = front.snapshot
        guard let report = front.remote, let previous = waiting?.last, state.sessions == sessions,
              state.reconciled, state.relaysUp == 1, state.relaysAdopted == 0, state.known.isEmpty,
              state.counted["duplicate"] == nil, state.counted["remoteStateDropped"] == nil,
              front.rows.isEmpty, state.storedThrough == (report.operations.receipt == nil ? 0 : 1),
              (0...1).contains(state.unanswered) else { return false }
        // Relay and publication counters can change without a new desk reading.
        if report == previous { return true }
        return submitted && waiting?.observe(report, stored: state.storedThrough, unanswered: state.unanswered) == true
    }

    func waitingConfirmed(_ report: RemoteDesk.Report) -> Bool {
        submitted && admitted && !failed && waiting?.confirms(report) == true
    }

    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        if let recovery {
            guard request == nil, waiting == nil, !failed, !Task.isCancelled,
                  !submitted || (admissions == 1 && allowLookup),
                  ticket?.device == access.owner.scope.device, ticket?.isRevoked == false,
                  front.snapshot.reconciled, front.snapshot.unanswered == 0, front.snapshot.storedThrough == 0,
                  front.rows.isEmpty, let report = front.remote,
                  recovery.admit(intent, using: access, in: report) else { failed = true; return false }
            submitted = true
            allowLookup = false
            guard await front.assistantIntent(intent, using: access) else { failed = true; return false }
            admissions += 1
            return true
        }
        if let waiting {
            guard request == nil, !submitted, !failed, !Task.isCancelled,
                  let report = front.remote, waiting.request.accepts(intent, using: access, in: report),
                  ticket?.device == access.owner.scope.device, ticket?.isRevoked == false,
                  front.snapshot.unanswered == 0, front.snapshot.storedThrough == 0, observeWaiting()
            else { failed = true; return false }
            if let early, !early.admit(intent, using: access, in: report) { failed = true; return false }
            submitted = true
            admitted = await front.assistantIntent(intent, using: access)
            if admitted, early != nil { admissions += 1 }
            if !admitted { failed = true }
            return admitted
        }
        guard let request else { return false }
        guard !submitted, !failed, !Task.isCancelled, request.accepts(intent, using: access),
              let report = front.remote, report.operations.access == access, report.operations.receipt == nil,
              request.contract.complete(report), report.state?.id == request.read.previous,
              ticket?.device == access.owner.scope.device, ticket?.isRevoked == false,
              front.snapshot.reconciled, front.snapshot.unanswered == 0, front.snapshot.storedThrough == 0,
              front.rows.isEmpty else { failed = true; return false }
        submitted = true
        admitted = await front.assistantIntent(intent, using: access)
        if !admitted { failed = true }
        return admitted
    }

    var stateKnown: Bool { front.hasReported && !front.ended && !front.snapshot.indeterminate }
    var pairingRemoved: String? { front.removal }
    var pairing: PairingWait? {
        let state = front.snapshot
        guard stateKnown, state.phase == .pairing, let end = state.pairingExpires else { return nil }
        return PairingWait(name: state.assistantName, expires: Date(timeIntervalSince1970: Double(end)))
    }

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        scans += 1
        let request = PairingTicket()
        guard scans == 1, gate.bind(code, ticket: request, cancel: { [weak self] in
            self?.front.cancel(request)
        }) else { return completion(.withdrawn) }
        ticket = request
        front.pair(code: code, ticket: request) { refusal in
            completion(refusal == nil ? nil : .storage)
        }
    }

    func cancelPairing() {
        if let ticket { front.cancel(ticket) }
    }

    var assistants: [Assistant] {
        let state = front.snapshot
        guard stateKnown, state.phase == .paired, let id = state.assistant else { return [] }
        let activity = RemoteMapping.assistantState(online: state.reconciled && state.relaysUp == 1,
            offlineSince: .distantPast, status: front.remote?.state?.status, stateAt: front.remote?.stateAt)
        return [Assistant(id: id, name: state.assistantName, computer: "", version: "", state: activity,
                          unread: 0, preview: "", accent: .sage)]
    }

    func pairingID(for id: String) -> String? { front.pairing(with: id) }
    func chatID(for id: String) -> String? { pairingID(for: id) == nil ? nil : front.chatIdentity }
    func composerGeneration(for id: String) -> Int { front.deletions(of: id) }
    func assistantOperations(for id: String) -> AssistantDesk.Report? {
        pairingID(for: id) == nil ? nil : front.remote?.operations
    }

    var notice: String? { nil }
    func dismissNotice() {}
    func dismissPairingRemoved() {}
    func markRead(assistantID: String) {}
    func messages(for id: String) -> [ChatMessage] { [] }
    func composer(for id: String) -> ComposerState { ComposerState() }
    func remote(for id: String) -> RemoteView? { nil }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func forget(assistantID: String, pairing: String?) { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func compose(_ text: String, for id: String) { XCTFail() }
    func record(_ on: Bool, for id: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) { XCTFail() }
    func attach(_ file: PickedFile, for id: String) { XCTFail() }
    func detach(_ fileID: UUID, for id: String) { XCTFail() }
    func sendComposed(to id: String, compressTooLarge: Bool) { XCTFail() }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) { XCTFail() }
    func send(_ draft: Draft, to id: String) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) { XCTFail() }
    func retry(_ messageID: UUID, assistantID: String) { XCTFail() }
    func stop(assistantID: String) { XCTFail() }
    func perform(_ action: AssistantAction, assistantID: String) { XCTFail() }
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail() }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { XCTFail(); return URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
}

extension ComputerLoopbackTests {
    /// Opt in only on the unsigned simulator model bundle. Inject the raw
    /// offer beside Info.plist after building and select only this method.
    @MainActor
    func testComputerLoopbackPairAndReadMain() async {
        await runLoopback(.readMain)
    }

    /// Select alone with a fresh offer from the refusal peer.
    @MainActor
    func testComputerLoopbackCreateRefusal() async {
        await runLoopback(.createRefusal)
    }

    /// Select alone with a fresh First offer from the isolated provisioning
    /// host. It must bind the sole phone, session, pairing, wipe and command
    /// number 1, validate the original ao. attempt and logical UUID, and
    /// commit one enabled Work with inherited settings in its temporary
    /// registry and lifecycle journal before replying. No simulated success.
    /// Answer ordinary state, directory and picker once per round. Match
    /// idle/free or working/working, keep First and its Small/High picker
    /// unchanged and return the new unkeyed, off row at revision + 1.
    /// The phone cannot attest those host writes or inspect ignored grants.
    /// The host must forbid grants, extra commands and chat independently.
    @MainActor
    func testComputerLoopbackCreatePending() async {
        await runLoopback(.createPending)
    }

    /// Select alone. The isolated host must provision once, retire the
    /// solo command context at join and ack #1 without a numbered reply.
    /// On the same session, freshly authorize #2 only as a lookup of the
    /// committed operation. Return its allocation on #2 and serve one new
    /// state, directory and picker. The host must independently verify its
    /// journal, single provisioning, exact traffic and absence of grants.
    /// This exercises explicit retry, without an automatic reconnect.
    @MainActor
    func testComputerLoopbackCreateRecovery() async {
        await runLoopback(.createRecovery)
    }

    /// Select alone with the resend peer. The peer must verify one exact
    /// retransmission during activation and no extra operation dispatch.
    @MainActor
    func testComputerLoopbackCreateResend() async {
        await runLoopback(.createResend)
    }

    /// Select alone with the early peer. It must authenticate both wraps
    /// of item one on the same live writer before activation, then commit
    /// once and answer that original request without a lookup.
    @MainActor
    func testComputerLoopbackCreateEarly() async {
        await runLoopback(.createEarly)
    }

    private enum Exercise { case readMain, createRefusal, createPending, createRecovery, createResend, createEarly }

    @MainActor
    private func runLoopback(_ scenario: Exercise) async {
        guard let offer = LoopbackOffer.injected(),
              let memory = URL(string: "%3Amemory%3A"), memory.path == ":memory:",
              let cache = NoUpdateCache(suiteName: UUID().uuidString) else {
            return XCTFail("Loopback prerequisites refused")
        }
        let keys = MemoryKeyStore()
        let files = MemoryLinkStorage(disk: MemoryDisk())
        let chat = SQLiteChatStore(url: memory, slot: .legacy, preparing: true)
        let recovery: RecoveryMonitor?
        switch scenario {
        case .createRecovery: recovery = RecoveryMonitor(main: offer.main, chat: chat, disk: files.disk, mode: .original)
        case .createResend: recovery = RecoveryMonitor(main: offer.main, chat: chat, disk: files.disk, mode: .resend)
        default: recovery = nil
        }
        let early = scenario == .createEarly ? EarlyMonitor(offer, chat: chat, disk: files.disk) : nil
        let monitor: (any LoopbackMonitor)?
        if let early { monitor = early } else { monitor = recovery }
        let sockets = PinnedSockets(offer) { port, deliver in
            guard let monitor else { return DirectSocket(port: port, deliver: deliver) }
            guard monitor.firstConnection() else { return NullRelaySocket() }
            let socket = DirectSocket(port: port) { event in
                monitor.inspect(event, keys: keys)
                return deliver(event)
            }
            return RecoverySocket(socket, monitor: monitor)
        }
        var configuration = PhoneHost.Configuration()
        configuration.assistantDiscovery = true
        configuration.files = FileConfiguration(blossom: BlossomClient(endpoint: { _ in nil }),
                                                hosts: [], vault: NoLoopbackFiles())
        let front = ChatFront { report in
            if let monitor {
                return PhoneHost(keys: keys, storage: files, chat: chat, factory: sockets,
                                 configuration: configuration) { update in
                    monitor.published(update)
                    report(update)
                }
            }
            let checked: @Sendable (PhoneHost.Update) -> Void = { [disk = files.disk] update in
                if case .state(let state, _) = update, state.unanswered == 1,
                   let operation = state.remote.operations.pending {
                    guard let owner = state.remote.operations.access?.owner, let bytes = disk.bytes(.app),
                          WaitingRequest.queued(bytes, operation: operation, owner: owner) else {
                        XCTFail("Unexpected numbered creation")
                        return report(update)
                    }
                }
                report(update)
            }
            return PhoneHost(keys: keys, storage: files, chat: chat, factory: sockets,
                             configuration: configuration, report: scenario == .createPending ? checked : report)
        }
        let endpoint = LoopbackEndpoint(front: front)
        endpoint.recovery = recovery
        endpoint.early = early
        let main = offer.main
        var approvals = 0
        var reservations = 0
        let installation = RouterInstallation()
        let router = installation.synchronous(consent: { candidate in
            approvals += 1
            return approvals == 1 && candidate.assistant == main && endpoint.gate.consume(candidate)
        }, scanner: endpoint.gate) { _ in
            AssistantLinkRouter.Factory(slots: { [.legacy] }, open: { slot in
                guard slot == .legacy else { throw TestFailure.injected }
                return .init(link: endpoint)
            }, association: { $0 == main ? .legacy : nil }, reserve: { _ in
                reservations += 1
                throw TestFailure.injected
            })
        }
        let store = AppStore(link: router, isLive: true, updateDefaults: cache, scannerConsent: endpoint.gate)
        let scanner = PairingScanner()
        front.onHost { host in await host.start() }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(45))
        @MainActor func waitForReport(_ ready: () -> Bool) async -> Bool {
            while !Task.isCancelled, clock.now < deadline, !endpoint.failed, !sockets.rejected,
                  scanner.problem == nil, !front.ended {
                if monitor?.failed == true { return false }
                if ready() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return false
        }

        @MainActor func pairedLink(_ target: AssistantTarget) -> Bool {
            let state = front.snapshot
            guard store.stateKnown, store.assistants.count == 1, store.target == target,
                  target == store.captureChat(main.hex), target.assistant == main.hex,
                  let scope = front.scope, scope.assistant == main.hex, target.chat == ChatFront.identity(scope),
                  target.pairing == scope.device, scope.device == keys.current?.publicKey.hex,
                  endpoint.ticket?.device == scope.device, endpoint.ticket?.isRevoked == false,
                  state.phase == .paired, state.reconciled, state.chatLoaded, !state.mustErase,
                  state.filesReceiving.isEmpty, state.filesSettled == 0, state.filesUnsaved.isEmpty,
                  state.unsettledDeletions.isEmpty, state.removedWhilePairing == nil,
                  state.assistant == main.hex, state.assistantName == "First", state.device == scope.device,
                  state.relaysUp == 1, state.relays.count == 1, state.relays.first?.up == true,
                  state.relays.first?.address == offer.relay.canonical,
                  let report = front.remote, report.scope == scope, report.operations.access?.owner.scope == scope
            else { return false }
            return approvals == 1 && endpoint.scans == 1 && router.pairing == nil
        }

        @MainActor func paired(_ target: AssistantTarget) -> Bool {
            pairedLink(target) && offer.matches(front.remote?.operations.directory)
        }

        @MainActor func createRefusal(_ target: AssistantTarget, owner: AssistantJournal.Owner) async {
            guard let contract = try? DeclineContract(main: main),
                  await waitForReport({
                      paired(target) && front.remote?.operations.refreshing == false
                  }), let initial = front.remote, initial.operations.access?.owner == owner,
                  contract.complete(initial), initial.operations.receipt == nil,
                  store.aiReport(for: target) == initial.operations.displayed, installation.installed === router,
                  front.snapshot.unanswered == 0, front.snapshot.storedThrough == 0, front.rows.isEmpty
            else { return XCTFail("Creation prerequisites missing") }
            let sessions = front.snapshot.sessions
            let ui = ChatPresentation()
            let panel = AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
            guard panel.sections.count == 1, let section = panel.sections.first, section.rows.map(\.target) == [target],
                  let action = ui.drawerAction(section, in: store), !action.recovering, action.source.main == target,
                  ui.create(action, panel: panel, in: store), let page = ui.page,
                  case .creation(_, let model) = page.content, model.flow.link === router,
                  model.state == .editing, model.inheritedModel == "Small" else { return XCTFail("Form unavailable") }
            model.select(.ginger)
            model.rename("Work")
            guard let button = model.button, !button.retry,
                  let request = DeclineRequest(contract, before: initial, operation: button.operation,
                                               since: SystemLinkClock().now().milliseconds),
                  button.access == request.access, paired(target), !sockets.rejected, !endpoint.failed,
                  !Task.isCancelled, clock.now < deadline else { return XCTFail("Unexpected creation request") }
            endpoint.request = request
            let submission = Task { @MainActor in
                guard !Task.isCancelled, clock.now < deadline, paired(target), !sockets.rejected else { return }
                await model.apply(button)
            }
            defer { submission.cancel() }

            // A numbered receipt invalidates both discovery readings and
            // requests ordinary state. Do not trigger a second refresh.
            guard await waitForReport({
                guard paired(target), let current = front.remote, !router.isSubmitting(on: main.hex),
                      front.snapshot.sessions == sessions, front.snapshot.unanswered == 0,
                      front.snapshot.storedThrough == 1, front.rows.isEmpty,
                      store.aiReport(for: target) == current.operations.displayed else { return false }
                return endpoint.confirmed(current) && model.state == .rejected(.nameTaken)
            }) else { return XCTFail("Authenticated refusal or fresh readings missing") }
            guard ui.visible(page, in: store), !ui.hasHandoff, model.takeCompletion() == nil,
                  model.button == nil, endpoint.gate.active == nil,
                  store.target == target else { return XCTFail("Unexpected retry or chat handoff") }
        }

        @MainActor func createPending(_ target: AssistantTarget, first: RemoteDesk.Report, started: Int64) async {
            guard let route = router.capture(main.hex), router.activeLink(for: route) === endpoint,
                  let access = first.operations.access, let directory = first.operations.directory,
                  let asked = first.stateAskedAt, asked >= started,
                  await waitForReport({ paired(target) && front.remote?.operations.refreshing == false }),
                  let initial = front.remote, initial.operations.access == access,
                  initial.operations.directory == directory, initial.state == first.state,
                  initial.stateAskedAt == asked, initial.stateAt == first.stateAt,
                  store.aiReport(for: target) == initial.operations.displayed, installation.installed === router,
                  store.scannerRouter === router, router.capture(main.hex) == route,
                  let saved = LinkFileProbe.read(files.load(.app)), saved.paired, saved.assistant == main.hex,
                  saved.generation == access.owner.scope.wipe, saved.items.isEmpty, saved.nextNumber == 1, saved.have == 0,
                  front.snapshot.unanswered == 0, front.snapshot.storedThrough == 0,
                  front.rows.isEmpty, store.messages.isEmpty, reservations == 0, endpoint.gate.active == nil
            else { return XCTFail("Missing fresh main reading") }

            let ui = ChatPresentation()
            let panel = AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
            guard panel.sections.count == 1, let section = panel.sections.first,
                  section.rows.map(\.target) == [target], section.rows.first?.portrait == .bree,
                  section.rows.first?.name == "First", section.rows.first?.selected == true,
                  let action = ui.drawerAction(section, in: store), !action.recovering, action.source.main == target,
                  action.access == access, action.primary == directory.entries.first?.identity,
                  action.source.revision == String(directory.revision), ui.create(action, panel: panel, in: store),
                  let page = ui.page, ui.visible(page, in: store), case .creation(let displayed, let model) = page.content,
                  displayed == action, model.flow.link === router, model.state == .editing, !model.hasRequest,
                  model.mainName == "First", model.computerName == directory.name, model.inheritedModel == "Small"
            else { return XCTFail("Unexpected creation form") }
            model.select(.ginger)
            model.rename("Work")
            guard model.character == .ginger, model.name == "Work", model.choice == nil, model.picker == nil,
                  let button = model.button, !button.retry, button.access == access,
                  let request = WaitingRequest(main: main, before: initial, operation: button.operation,
                                               since: SystemLinkClock().now().milliseconds)
            else { return XCTFail("Unexpected creation request") }
            if let early, !early.arm(request, sessions: front.snapshot.sessions) { return XCTFail(early.status) }
            endpoint.arm(request)
            let submission = Task { @MainActor in
                guard !Task.isCancelled, clock.now < deadline, !endpoint.failed, !sockets.rejected,
                      SystemLinkClock().now().seconds < offer.expires, paired(target), reservations == 0,
                      router.capture(main.hex) == route, !router.isSubmitting(on: main.hex),
                      front.remote == initial, store.aiReport(for: target) == initial.operations.displayed,
                      ui.visible(page, in: store), !ui.hasHandoff, model.button == button else { return }
                await model.apply(button)
            }
            defer { submission.cancel() }

            // Only the numbered reply may initiate the second round.
            guard await waitForReport({
                guard let current = front.remote, endpoint.waitingConfirmed(current), pairedLink(target),
                      front.snapshot.unanswered == 0, front.snapshot.storedThrough == 1,
                      !router.isSubmitting(on: main.hex), store.aiReport(for: target) == current.operations.displayed
                else { return false }
                if let early, !early.confirmed(current) { return false }
                return model.state == .created
            }), let current = front.remote, let result = current.operations.receipt,
                let next = current.operations.directory, request.rediscovered(next, result: result),
                ui.visible(page, in: store), !ui.hasHandoff, model.hasRequest, model.button == nil,
                let completion = model.takeCompletion(), completion.computer == main,
                completion.identity == result.target, completion.operationID == button.operation.operationID,
                completion.revision == next.revision, model.takeCompletion() == nil
            else { return XCTFail("Missing applied creation or authenticated rediscovery") }

            ui.created(completion, from: page, in: store)
            ui.didDismiss(in: store)
            await ui.advance(in: store)
            let updated = AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
            guard !Task.isCancelled, clock.now < deadline, !sockets.rejected, pairedLink(target),
                  action.origin.current(in: store), ui.page == nil, ui.hasHandoff,
                  ui.awaitingChat == request.operation.operationID, model.button == nil,
                  front.remote == current, endpoint.waitingConfirmed(current), store.aiReport(for: target) == current.operations.displayed,
                  router.capture(main.hex) == route, router.activeLink(for: route) === endpoint,
                  !router.isSubmitting(on: main.hex), !router.needsCatalogRecovery, reservations == 0,
                  endpoint.gate.active == nil, front.rows.isEmpty, store.messages.isEmpty,
                  front.snapshot.unanswered == 0, front.snapshot.storedThrough == 1,
                  let final = LinkFileProbe.read(files.load(.app)), final.nextNumber == 2, final.have == 1,
                  final.items.isEmpty, final.generation == saved.generation, final.assistant == saved.assistant, final.paired,
                  updated.sections.count == 1, let group = updated.sections.first,
                  group.id == .computer(main.hex), group.name == directory.name, !group.unreachable,
                  group.rows.count == 2, group.rows.first?.target == target, updated.current?.target == target,
                  let work = group.rows.last, work.id == .member(computer: main.hex, profile: result.target.id,
                                                                generation: result.target.generation, place: nil),
                  work.name == "Work", work.portrait == .ginger, work.state == .off, work.unread == 0,
                  !work.selected, work.target == nil, updated.selection(for: work) == nil
            else { return XCTFail("Expected Work to remain off and awaiting its own link") }
            if let early { XCTAssertTrue(early.confirmed(current), early.status) }
        }

        @MainActor func createRecovery(_ target: AssistantTarget, first: RemoteDesk.Report, started: Int64) async {
            guard let recovery, let route = router.capture(main.hex), router.activeLink(for: route) === endpoint,
                  let access = first.operations.access, let directory = first.operations.directory,
                  let asked = first.stateAskedAt, asked >= started,
                  await waitForReport({ paired(target) && front.remote?.operations.refreshing == false }),
                  let initial = front.remote, initial.operations.access == access,
                  initial.operations.directory == directory, initial.state == first.state,
                  initial.stateAskedAt == asked, initial.stateAt == first.stateAt,
                  store.aiReport(for: target) == initial.operations.displayed, installation.installed === router,
                  store.scannerRouter === router, router.capture(main.hex) == route,
                  let saved = LinkFileProbe.read(files.load(.app)), saved.paired, saved.assistant == main.hex,
                  saved.generation == access.owner.scope.wipe, saved.items.isEmpty, saved.nextNumber == 1, saved.have == 0,
                  front.snapshot.unanswered == 0, front.snapshot.storedThrough == 0,
                  front.rows.isEmpty, store.messages.isEmpty, reservations == 0, endpoint.gate.active == nil
            else { return XCTFail("Missing fresh main reading for recovery") }

            let ui = ChatPresentation()
            let panel = AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
            guard panel.sections.count == 1, let section = panel.sections.first,
                  section.rows.map(\.target) == [target], section.rows.first?.portrait == .bree,
                  section.rows.first?.name == "First", section.rows.first?.selected == true,
                  let action = ui.drawerAction(section, in: store), !action.recovering, action.source.main == target,
                  action.access == access, action.primary == directory.entries.first?.identity,
                  action.source.revision == String(directory.revision), ui.create(action, panel: panel, in: store),
                  let page = ui.page, ui.visible(page, in: store), case .creation(let displayed, let model) = page.content,
                  displayed == action, model.flow.link === router, model.state == .editing, !model.hasRequest,
                  model.mainName == "First", model.computerName == directory.name, model.inheritedModel == "Small"
            else { return XCTFail("Unexpected initial creation form") }
            model.select(.ginger)
            model.rename("Work")
            guard model.character == .ginger, model.name == "Work", model.choice == nil, model.picker == nil,
                  let button = model.button, !button.retry, button.access == access,
                  let request = WaitingRequest(main: main, before: initial, operation: button.operation,
                                               since: SystemLinkClock().now().milliseconds),
                  recovery.arm(request, sessions: front.snapshot.sessions)
            else { return XCTFail("Unexpected initial creation request") }

            @MainActor func currentForm(_ report: RemoteDesk.Report) -> Bool {
                !Task.isCancelled && clock.now < deadline && !endpoint.failed && !sockets.rejected && !recovery.failed &&
                    SystemLinkClock().now().seconds < offer.expires && paired(target) && reservations == 0 &&
                    router.capture(main.hex) == route && router.activeLink(for: route) === endpoint &&
                    !router.isSubmitting(on: main.hex) && !router.needsCatalogRecovery && endpoint.gate.active == nil &&
                    front.remote == report && report.operations.access == access && report.operations.receipt == nil &&
                    store.aiReport(for: target) == report.operations.displayed && action.origin.current(in: store) &&
                    ui.visible(page, in: store) && !ui.hasHandoff && front.rows.isEmpty && store.messages.isEmpty &&
                    front.snapshot.unanswered == 0 && front.snapshot.storedThrough == 0
            }

            let submission = Task { @MainActor in
                guard currentForm(initial), model.button == button else { return }
                await model.apply(button)
            }
            defer { submission.cancel() }
            guard await waitForReport({
                guard let report = front.remote, recovery.held(report), endpoint.admissions == 1,
                      currentForm(report) else { return false }
                return model.state == .unconfirmed && model.hasRequest
            }), let held = front.remote, let retry = model.button, retry.retry, retry.access == access,
                retry.operation.json == request.operation.json, model.takeCompletion() == nil,
                let acked = LinkFileProbe.read(files.load(.app)), acked.nextNumber == 2, acked.have == 0,
                acked.items.isEmpty, acked.paired, acked.assistant == saved.assistant, acked.generation == saved.generation
            else { return XCTFail("Expected one unconfirmed creation and its recoverable journal") }

            let retryAt = SystemLinkClock().now().milliseconds
            let lookup = Task { @MainActor in
                guard currentForm(held), recovery.held(held), model.button == retry else { return }
                // Leave the endpoint closed to a second intent during the stale tap.
                await model.apply(button)
                guard currentForm(held), recovery.held(held), model.button == retry, model.state == .unconfirmed,
                      model.takeCompletion() == nil, endpoint.admissions == 1,
                      LinkFileProbe.read(files.load(.app)) == acked else { return }
                endpoint.allowLookup = true
                await model.apply(retry)
            }
            defer { lookup.cancel() }

            guard await waitForReport({
                guard let current = front.remote, recovery.confirmed(current), pairedLink(target),
                      endpoint.admissions == 2, !endpoint.allowLookup,
                      front.snapshot.unanswered == 0, front.snapshot.storedThrough == 1,
                      !router.isSubmitting(on: main.hex), store.aiReport(for: target) == current.operations.displayed
                else { return false }
                return model.state == .created
            }), let current = front.remote, let result = current.operations.receipt,
                let refreshed = current.stateAskedAt, refreshed >= retryAt,
                let next = current.operations.directory, request.rediscovered(next, result: result),
                ui.visible(page, in: store), !ui.hasHandoff, model.hasRequest, model.button == nil,
                let completion = model.takeCompletion(), completion.computer == main,
                completion.identity == result.target, completion.operationID == button.operation.operationID,
                completion.revision == next.revision, model.takeCompletion() == nil
            else { return XCTFail("Expected a single applied lookup and fresh discovery") }

            ui.created(completion, from: page, in: store)
            ui.didDismiss(in: store)
            await ui.advance(in: store)
            let updated = AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
            guard !Task.isCancelled, clock.now < deadline, !sockets.rejected, pairedLink(target),
                  action.origin.current(in: store), ui.page == nil, ui.hasHandoff,
                  ui.awaitingChat == request.operation.operationID, model.button == nil,
                  front.remote == current, recovery.confirmed(current), store.aiReport(for: target) == current.operations.displayed,
                  router.capture(main.hex) == route, router.activeLink(for: route) === endpoint,
                  !router.isSubmitting(on: main.hex), !router.needsCatalogRecovery, reservations == 0,
                  endpoint.gate.active == nil, front.rows.isEmpty, store.messages.isEmpty,
                  front.snapshot.unanswered == 0, front.snapshot.storedThrough == 1,
                  let final = LinkFileProbe.read(files.load(.app)), final.nextNumber == 3, final.have == 1,
                  final.items.isEmpty, final.generation == saved.generation, final.assistant == saved.assistant, final.paired,
                  updated.sections.count == 1, let group = updated.sections.first,
                  group.id == .computer(main.hex), group.name == directory.name, !group.unreachable,
                  group.rows.count == 2, group.rows.first?.target == target, updated.current?.target == target,
                  let work = group.rows.last, work.id == .member(computer: main.hex, profile: result.target.id,
                                                                generation: result.target.generation, place: nil),
                  work.name == "Work", work.portrait == .ginger, work.state == .off, work.unread == 0,
                  !work.selected, work.target == nil, updated.selection(for: work) == nil
            else { return XCTFail("Recovered Work must remain off and awaiting its own link") }
        }

        @MainActor func exercise() async {
            guard await waitForReport({ store.canOpenScanner && front.snapshot.phase == .unpaired }),
                  front.snapshot.device == nil, front.snapshot.known.isEmpty, !front.snapshot.mustErase,
                  front.snapshot.unsettledDeletions.isEmpty, store.assistants.isEmpty else {
                return XCTFail("Initial host unavailable")
            }
            let started = SystemLinkClock().now().milliseconds
            scanner.open(store)
            scanner.read(offer.payload, input: scanner.input, camera: true)
            guard let review = scanner.review, review.assistant == main.hex, review.name == "First",
                  review.expires == offer.expires else { return XCTFail("Review refused") }
            scanner.connect(review.id)
            guard await waitForReport({ scanner.ready != nil }), let target = scanner.ready,
                  target.assistant == main.hex, scanner.finish(target), endpoint.gate.active == nil else {
                return XCTFail("Scanner handoff failed")
            }
            guard await waitForReport({
                paired(target) && front.remote?.state != nil && front.remote?.asking == false
            }), let scope = front.scope, let report = front.remote, let previous = report.state?.id,
                let owner = report.operations.access?.owner, let identity = report.operations.directory?.entries.first?.identity
            else { return XCTFail("Main discovery or initial read missing") }

            if scenario == .createRefusal {
                return await createRefusal(target, owner: owner)
            }
            if scenario == .createPending {
                return await createPending(target, first: report, started: started)
            }
            if scenario == .createEarly {
                guard early != nil else { return XCTFail("Missing early monitor") }
                return await createPending(target, first: report, started: started)
            }
            if scenario == .createRecovery || scenario == .createResend {
                return await createRecovery(target, first: report, started: started)
            }

            let read = StateRead(scope: scope, previous: previous, since: SystemLinkClock().now().milliseconds)
            front.refreshState()
            guard await waitForReport({
                guard paired(target), let current = front.remote, current.operations.access?.owner == owner,
                      current.operations.directory?.entries.first?.identity == identity else { return false }
                return read.confirmed(by: current)
            }) else { return XCTFail("Fresh state reply missing") }
        }

        await exercise()
        // Every exit, including a failed wait or cancellation, reaches here.
        scanner.close()
        router.background()
        sockets.shutdown()
        front.onHost { host in await host.stop() }
        let stopBy = clock.now.advanced(by: .seconds(5))
        while !front.ended, clock.now < stopBy {
            if Task.isCancelled { await Task.yield() }
            else { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertTrue(front.ended && !sockets.rejected && !endpoint.failed && !Task.isCancelled)
        if scenario == .createPending {
            XCTAssertTrue(approvals == 1 && endpoint.scans == 1 && reservations == 0)
        }
        if let early {
            XCTAssertTrue(early.complete && approvals == 1 && endpoint.scans == 1 && reservations == 0 &&
                          endpoint.admissions == 1 && !endpoint.allowLookup, early.status)
        }
        if let recovery {
            XCTAssertTrue(!recovery.failed && approvals == 1 && endpoint.scans == 1 && reservations == 0 &&
                          endpoint.admissions == 2 && !endpoint.allowLookup)
        }
    }
}

@MainActor
private final class WorkRun {
    let offer: LoopbackOffer
    let pin: WorkPin
    let publication: WorkRoster.Publication
    let requireRepeat: Bool
    let diagnostic: KeyedFailure?
    let main: WorkEndpoint
    let installation = RouterInstallation()
    let scanner = PairingScanner()
    let ui = ChatPresentation()
    let clock = ContinuousClock()
    let deadline: ContinuousClock.Instant
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let timeout: DispatchSourceTimer
    private var admission: Task<Void, Never>?
    private var slots: [LinkSlot] = [.legacy]
    private var opened: [LinkSlot] = []
    private var approvals = 0
    private var reservations = 0
    private var binding: LinkAssociation?
    private var work: WorkEndpoint?
    private var router: AssistantLinkRouter!
    private var store: AppStore!
    private var turns = 0
    private var running = false
    private var closing = false
    private var failed = false
    private var route: AssistantLinkRouter.Target?
    private var joined: AssistantLinkRouter.Target?
    private var finalDirectory: ComputerDirectory?
    private var creationReceipt: AssistantOperationResult?
    private var workOwner: AssistantJournal.Owner?
    private var rows: [ChatRow] = []
    private var drainWait: KeyedDrainWait

    func takeDrainFailure() -> String? {
        drainWait.takeFailure()
    }

    init(offer: LoopbackOffer, pin: WorkPin, cache: NoUpdateCache,
         publication: WorkRoster.Publication = .sameRevision, diagnostic: KeyedFailure? = nil,
         requireRepeat: Bool = false) throws {
        guard !requireRepeat || publication == .nextRevision else { throw WorkFailure.submission }
        self.offer = offer
        self.pin = pin
        self.publication = publication
        self.requireRepeat = requireRepeat
        drainWait = KeyedDrainWait(requireRepeat: requireRepeat)
        self.diagnostic = diagnostic
        deadline = clock.now.advanced(by: .seconds(45))
        let signal = changes.continuation
        main = try WorkEndpoint(offer, pin: pin, diagnostic: diagnostic, signal: signal, requireRepeat: requireRepeat)
        timeout = DispatchSource.makeTimerSource(queue: .main)
        timeout.setEventHandler { signal.finish() }
        timeout.schedule(deadline: .now() + .seconds(45))
        timeout.resume()
        let gate = main.base.gate
        router = installation.synchronous(consent: { [weak self] candidate in
            guard let self else { return false }
            approvals += 1
            return approvals == 1 && candidate.assistant == offer.main && candidate.name == "First" &&
                candidate.relays == [offer.relay.canonical] && candidate.expiresAt == offer.expires && gate.consume(candidate)
        }, scanner: gate) { _ in
            AssistantLinkRouter.Factory(slots: { [weak self] in
                    guard let self else { throw WorkFailure.reservation }
                    return slots
                },
                open: { [weak self] slot in
                    guard let self else { throw WorkFailure.reservation }
                    return try open(slot)
                },
                association: { $0 == offer.main ? .legacy : nil },
                reserve: { [weak self] key in
                    guard let self else { throw WorkFailure.reservation }
                    return try reserve(key)
                },
                enrollmentAssociation: { [weak self] key in
                    guard let self, self.proof(key) != nil, self.work?.keys.current == nil else {
                        diagnostic?.pin("Keyed stage 122")
                        throw WorkFailure.reservation
                    }
                    return slots.contains(.additional(key)) ? .additional(key) : nil
                })
        }
        store = AppStore(link: router, isLive: true, updateDefaults: cache, scannerConsent: gate)
        let reload = router.onChange
        router.onChange = {
            reload?()
            signal.yield(())
        }
    }

    private var eligible: Bool {
        !closing && !failed && !Task.isCancelled && clock.now < deadline &&
            !main.failed && !main.front.ended && work?.failed != true && work?.front.ended != true &&
            scanner.problem == nil && approvals <= 1 && reservations <= 1
    }

    var problem: WorkFailure? { main.monitor.problem ?? work?.monitor.problem }

    private func wait(_ ready: () -> Bool) async -> Bool {
        guard eligible else { return false }
        if ready() { return true }
        for await _ in changes.stream {
            guard eligible else { return false }
            if ready() { return true }
        }
        return false
    }

    // Include local host admission in the same deadline as the wire exchange.
    private func admit(_ submit: @escaping @MainActor () async -> Bool) async -> Bool {
        guard eligible, admission == nil else { return false }
        admission = Task { @MainActor [self] in
            defer {
                admission = nil
                changes.continuation.yield(())
            }
            guard eligible, await submit() else {
                diagnostic?.pin("Keyed stage 119")
                failed = true
                return
            }
        }
        return await wait { admission == nil }
    }

    private func proof(_ key: LinkPublicKey) -> LinkAssociation? {
        guard eligible, turns == 1, running, main.enrollmentLive, let report = main.front.remote,
              router.capture(offer.main.hex) == route, store.target == store.captureChat(offer.main.hex),
              main.front.snapshot.storedThrough == 2, main.front.rows.isEmpty,
              main.base.ticket?.device == report.scope?.device, main.base.ticket?.isRevoked == false,
              main.keys.current?.publicKey.hex == report.scope?.device else { return nil }
        return main.monitor.reservation(key, report: report)
    }

    private func reserve(_ key: LinkPublicKey) throws -> LinkSlot {
        reservations += 1
        guard reservations == 1, slots == [.legacy], opened == slots, binding == nil, work == nil,
              let association = proof(key) else {
            diagnostic?.pin("Keyed stage 123")
            throw WorkFailure.reservation
        }
        binding = association
        slots.append(.additional(key))
        return .additional(key)
    }

    private func open(_ slot: LinkSlot) throws -> AssistantLinkRouter.Endpoint {
        guard slots.contains(slot), !opened.contains(slot), !closing else {
            diagnostic?.pin("Keyed stage 124")
            throw WorkFailure.reservation
        }
        opened.append(slot)
        if slot == .legacy { return .init(link: main) }
        guard let key = slot.assistant, let binding, proof(key) == binding, work == nil else {
            diagnostic?.pin("Keyed stage 125")
            throw WorkFailure.reservation
        }
        let extra = try WorkEndpoint(offer, pin: pin, binding: binding, diagnostic: diagnostic, signal: changes.continuation)
        work = extra
        return .init(link: extra)
    }

    private var panel: AssistantPanel {
        AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
    }

    private func original(_ first: AssistantTarget, through number: Int64) -> Bool {
        originalGap(first, through: number) == nil
    }

    private func originalGap(_ first: AssistantTarget, through number: Int64) -> KeyedDrainWait.Gap? {
        guard let route, router.capture(offer.main.hex) == route else { return .route }
        guard router.activeLink(for: route) === main else { return .activeLink }
        guard store.captureChat(offer.main.hex) == first else { return .capture }
        if let gap = main.settlementGap(first, through: number) { return gap }
        guard main.base.ticket?.device == first.pairing else { return .ticket }
        guard main.base.ticket?.isRevoked == false else { return .revoked }
        guard store.aiReport(for: first) == main.front.remote?.operations.displayed else { return .aiReport }
        guard main.front.rows.isEmpty else { return .rows }
        guard main.sent == nil else { return .sent }
        guard installation.installed === router else { return .installation }
        guard store.scannerRouter === router else { return .scanner }
        guard !router.needsCatalogRecovery else { return .catalog }
        guard !router.isSubmitting(on: offer.main.hex) else { return .submitting }
        guard router.pairing == nil else { return .pairing }
        guard approvals == 1 else { return .approvals }
        guard main.base.scans == 1 else { return .scans }
        guard main.base.gate.active == nil else { return .consent }
        return nil
    }

    private func handoff(_ roster: WorkRoster, first: AssistantTarget, target: AssistantTarget) -> Bool {
        guard publication == .nextRevision else { return true }
        let drawer = panel
        guard let work, let binding, let directory = finalDirectory, let owner = workOwner,
              let primary = main.front.remote, let extra = work.front.remote,
              primary.operations.directory == directory, extra.operations.access?.owner == owner,
              roster.keyedReports(first: primary.operations, work: extra.operations, binding: binding),
              store.aiReport(for: first) == primary.operations.displayed, store.aiReport(for: target) == extra.operations.displayed,
              main.front !== work.front, main.monitor.disk !== work.monitor.disk,
              main.keys.current?.publicKey == binding.mainPhone, work.keys.current?.publicKey == binding.device,
              work.monitor.binding == binding, work.slot == .additional(work.monitor.key),
              let row = directory.entries.last, extra.state?.status?.working == (row.state == .working),
              drawer.sections.count == 1, let group = drawer.sections.first, group.creation?.main == first,
              group.creation?.revision == String(directory.revision), group.rows.map(\.target) == [first, target],
              let member = group.rows.last, member.id == .member(computer: offer.main.hex, profile: row.identity.id,
                  generation: row.identity.generation, place: target.place),
              member.name == row.name, member.portrait == .ginger, drawer.selection(for: member) == target
        else { return false }
        return member.state == (row.state == .working ? .working : .ready)
    }

    private func scan() async throws -> AssistantTarget {
        guard await wait({ store.canOpenScanner && main.enrollmentVacant }) else {
            diagnostic?.pin("Keyed stage 101")
            throw WorkFailure.connection
        }
        guard opened == [.legacy], main.front.snapshot.device == nil, store.assistants.isEmpty else {
            diagnostic?.pin("Keyed stage 102")
            throw WorkFailure.connection
        }
        let start = SystemLinkClock().now().milliseconds
        scanner.open(store)
        scanner.read(offer.payload, input: scanner.input, camera: true)
        guard let review = scanner.review, review.assistant == offer.main.hex, review.name == "First",
              review.expires == offer.expires else {
            diagnostic?.pin("Keyed stage 103")
            throw WorkFailure.connection
        }
        scanner.connect(review.id)
        guard await wait({ scanner.ready != nil }), let first = scanner.ready else {
            diagnostic?.pin("Keyed stage 104")
            throw WorkFailure.connection
        }
        guard scanner.finish(first) else {
            diagnostic?.pin("Keyed stage 105")
            throw WorkFailure.connection
        }
        guard first.assistant == offer.main.hex else {
            diagnostic?.pin("Keyed stage 106")
            throw WorkFailure.connection
        }
        route = router.capture(offer.main.hex)
        guard await wait({ original(first, through: 0) }) else {
            diagnostic?.pin("Keyed stage 107")
            throw WorkFailure.discovery
        }
        guard let report = main.front.remote, let asked = report.stateAskedAt, asked >= start else {
            diagnostic?.pin("Keyed stage 108")
            throw WorkFailure.discovery
        }
        guard offer.matches(report.operations.directory),
              main.reads == 1, store.target == first, store.messages.isEmpty, store.assistants.count == 1
        else {
            diagnostic?.pin("Keyed stage 109")
            throw WorkFailure.discovery
        }
        return first
    }

    private func create(_ first: AssistantTarget) async throws -> WorkRoster {
        let drawer = panel
        guard let initial = main.front.remote, drawer.sections.count == 1, let section = drawer.sections.first,
              section.rows.map(\.target) == [first], section.rows.first?.portrait == .bree,
              let action = ui.drawerAction(section, in: store), !action.recovering, action.source.main == first,
              action.access == initial.operations.access, ui.create(action, panel: drawer, in: store),
              let page = ui.page, ui.visible(page, in: store), case .creation(let displayed, let model) = page.content,
              displayed == action, model.flow.link === router, model.state == .editing, !model.hasRequest,
              model.mainName == "First", model.inheritedModel == "Small" else {
            diagnostic?.pin("Keyed stage 110")
            throw WorkFailure.submission
        }
        model.select(.ginger)
        model.rename("Work")
        guard let button = model.button, !button.retry, button.access == action.access,
              model.choice == nil, model.picker == nil, original(first, through: 0), eligible,
              SystemLinkClock().now().seconds < offer.expires,
              let request = WaitingRequest(main: offer.main, before: initial, operation: button.operation,
                                           since: SystemLinkClock().now().milliseconds) else {
            diagnostic?.pin("Keyed stage 111")
            throw WorkFailure.submission
        }
        main.creation = request
        guard await admit({ [self] in
            guard original(first, through: 0), store.target == first, main.front.remote == initial,
                  ui.visible(page, in: store), model.button == button, !ui.hasHandoff,
                  SystemLinkClock().now().seconds < offer.expires else { return false }
            await model.apply(button)
            return main.submitted
        }) else {
            diagnostic?.pin("Keyed stage 112")
            throw WorkFailure.evidence
        }
        guard await wait({ original(first, through: 1) && model.state == .created }) else {
            diagnostic?.pin("Keyed stage 113")
            throw WorkFailure.evidence
        }
        guard main.submitted, model.button == nil, ui.visible(page, in: store),
              let after = main.front.remote, let result = after.operations.receipt,
              let access = after.operations.access, access != request.access, access.owner == request.access.owner,
              after.operations.picker?.json == initial.operations.picker?.json,
              request.read.confirmed(by: after), after.state?.status?.working == initial.state?.status?.working,
              let directory = after.operations.directory, let completion = model.takeCompletion(),
              completion.computer == offer.main, completion.operationID == request.operation.operationID,
              completion.identity == result.target, completion.revision == directory.revision,
              model.takeCompletion() == nil else {
            diagnostic?.pin("Keyed stage 114")
            throw WorkFailure.evidence
        }
        let roster = WorkRoster(request: request, created: result)
        guard roster.accepts(directory, allowOff: true, publication: publication) else {
            diagnostic?.pin("Keyed stage 115")
            throw WorkFailure.discovery
        }
        ui.created(completion, from: page, in: store)
        ui.didDismiss(in: store)
        await ui.advance(in: store)
        guard ui.page == nil, ui.awaitingChat == completion.operationID, store.target == first,
              panel.sections.count == 1, let group = panel.sections.first, group.id == .computer(offer.main.hex),
              group.rows.count == 2, group.rows.first?.target == first, let row = group.rows.last,
              row.id == .member(computer: offer.main.hex, profile: result.target.id,
                                generation: result.target.generation, place: nil),
              row.name == "Work", row.portrait == .ginger, row.target == nil, panel.selection(for: row) == nil,
              reservations == 0, store.messages.isEmpty else {
            diagnostic?.pin("Keyed stage 116")
            throw WorkFailure.discovery
        }

        if directory.entries.last?.state == .off {
            // A real new inquiry is the peer's barrier for worker readiness.
            // It refreshes the desk only. Never invent a state_changed event.
            main.refreshOff = true
            guard row.state == .off, await admit({ [self] in
                guard original(first, through: 1), main.front.remote == after, store.target == first else { return false }
                return await router.assistantIntent(.refresh, using: access)
            }) else {
                diagnostic?.pin("Keyed stage 117")
                throw WorkFailure.discovery
            }
            guard await wait({ original(first, through: 1) && main.front.remote?.operations.access != access }),
                  !main.refreshOff, main.front.remote?.state == after.state else {
                diagnostic?.pin("Keyed stage 118")
                throw WorkFailure.discovery
            }
        }
        return roster
    }

    private func join(_ roster: WorkRoster, first: AssistantTarget) async throws -> AssistantTarget {
        guard eligible, original(first, through: 1), let report = main.front.remote,
              let access = report.operations.access, access.owner == roster.request.access.owner,
              report.operations.receipt == roster.created, let directory = report.operations.directory,
              roster.accepts(directory, publication: publication),
              report.operations.picker?.json == roster.request.before.operations.picker?.json,
              store.target == first, store.assistants.count == 1, main.monitor.arm(.enroll, report: report)
        else {
            diagnostic?.pin("Keyed stage 120")
            throw WorkFailure.discovery
        }
        installation.startAutomaticEnrollment(router, firstKeys: true) { [weak self] delay, fire in
            AutomaticEnrollment.timer(after: delay) { [weak self] in
                guard let self, !self.closing else { return }
                defer { self.changes.continuation.yield(()) }
                turns += 1
                guard turns == 1, delay == 0, eligible else {
                    diagnostic?.pin("Keyed stage 121")
                    failed = true
                    return
                }
                running = true
                await fire()
                running = false
            }
        }
        guard await wait({
            guard !running, main.refreshed, original(first, through: 2), let work,
                  let target = store.captureChat(work.monitor.key.hex) else { return false }
            return work.settled(target, through: 0)
        }) else {
            diagnostic?.pin("Keyed stage 126")
            throw WorkFailure.reservation
        }
        guard let work, let binding, let key = binding.target.key, let final = main.front.remote,
              let last = final.operations.access, last.owner == access.owner, last != access,
              final.operations.receipt == roster.created, final.state == report.state,
              final.operations.picker?.json == report.operations.picker?.json,
              let resolved = final.operations.directory,
              roster.accepts(resolved, resolved: binding.target, publication: publication),
              resolved.entries.last?.state == directory.entries.last?.state else {
            diagnostic?.pin("Keyed stage 127")
            throw WorkFailure.reservation
        }
        guard let extra = work.front.remote,
              let owner = extra.operations.access?.owner, owner.scope.device == binding.device.hex,
              extra.operations.picker?.context.target == binding.target, extra.operations.receipt == nil,
              extra.state?.status?.working == (resolved.entries.last?.state == .working) else {
            diagnostic?.pin("Keyed stage 128")
            throw WorkFailure.reservation
        }
        guard let target = store.captureChat(key.hex), target.pairing == binding.device.hex, target.chat != first.chat,
              store.aiReport(for: target) == extra.operations.displayed, store.target == first, store.messages.isEmpty,
              store.assistants.count == 2, panel.sections.count == 1,
              panel.sections.first?.rows.map(\.target) == [first, target], work.reads == 0,
              work.front.rows.isEmpty, work.base.scans == 0, work.base.ticket == nil, reservations == 1,
              slots == [.legacy, .additional(key)], opened == slots,
              let second = router.capture(key.hex), router.activeLink(for: second) === work,
              ui.awaitingChat == roster.created.operationID else {
            diagnostic?.pin("Keyed stage 129")
            throw WorkFailure.reservation
        }
        joined = second
        workOwner = owner
        finalDirectory = resolved
        creationReceipt = roster.created
        guard handoff(roster, first: first, target: target) else {
            diagnostic?.pin("Keyed stage 130")
            throw WorkFailure.reservation
        }
        await ui.advance(in: store)
        guard !ui.hasHandoff, store.target == target, store.messages.isEmpty, work.reads == 1,
              main.reads == 1, panel.current?.target == target else {
            diagnostic?.pin("Keyed stage 131")
            throw WorkFailure.chat
        }
        return target
    }

    func exercise() async throws {
        let first = try await scan()
        let roster = try await create(first)
        let target = try await join(roster, first: first)
        guard eligible, let work, let joined, original(first, through: 2),
              store.send(Draft(text: WorkItem.question), to: target), let sent = work.sent,
              store.selectChat(first), store.messages.isEmpty else {
            diagnostic?.pin("Keyed stage 132")
            throw WorkFailure.chat
        }
        await ui.advance(in: store)
        guard await wait({
            drainWait.ready(first: originalGap(first, through: 2),
                            work: work.settlementGap(target, through: 1),
                            firstDrain: main.monitor.drainGap(rows: main.front.rows, sent: nil),
                            workDrain: work.monitor.drainGap(rows: work.front.rows, sent: sent),
                            eligible: eligible)
        }) else {
            diagnostic?.pin("Keyed stage 133")
            throw WorkFailure.drain
        }
        guard store.target == first, store.messages.isEmpty, main.reads == 2, work.reads == 1,
              router.capture(target.assistant) == joined, router.activeLink(for: joined) === work,
              main.front.remote?.operations.directory == finalDirectory,
              main.front.remote?.operations.receipt == roster.created, store.selectChat(target),
              handoff(roster, first: first, target: target),
              store.messages.map(\.text) == [WorkItem.question, WorkItem.answer],
              store.messages.allSatisfy({ $0.chatTarget == target }), work.reads == 2,
              work.base.scans == 0, turns == 1, !running, eligible else {
            diagnostic?.pin("Keyed stage 134")
            throw WorkFailure.drain
        }
        rows = work.front.rows
    }

    func stop() async -> Bool {
        closing = true
        admission?.cancel()
        timeout.cancel()
        changes.continuation.finish()
        scanner.close()
        router.onChange = nil
        router.background()
        let endpoints = [main] + (work.map { [$0] } ?? [])
        let stopBy = clock.now.advanced(by: .seconds(5))
        for endpoint in endpoints {
            endpoint.sockets.shutdown()
            endpoint.front.onHost { host in await host.stop() }
        }
        while (admission != nil || running || endpoints.contains(where: { !$0.front.ended })), clock.now < stopBy {
            await Task.yield()
        }
        guard admission == nil, !failed, !running, !Task.isCancelled, endpoints.count == 2,
              approvals == 1, reservations == 1,
              endpoints.allSatisfy({ $0.front.ended && $0.monitor.stopped && !$0.failed && $0.keys.saves == 1 }),
              let work, let owner = workOwner, let directory = finalDirectory, let request = main.creation,
              let binding, let key = binding.target.key, let sent = work.sent,
              !requireRepeat || (main.monitor.repeatDrained && work.monitor.repeatDrained),
              main.monitor.drained(rows: [], sent: nil), work.monitor.drained(rows: rows, sent: sent)
        else {
            diagnostic?.pin("Keyed stage 160")
            return false
        }
        // The SQLite handles now have no actor using them. Read back both
        // journals and both possible chat destinations in each database.
        for endpoint in endpoints {
            let primary = endpoint === main
            let expected = primary ? request.access.owner : owner
            let through: Int64 = primary ? 2 : 1
            guard let bytes = endpoint.monitor.disk.bytes(.app),
                  WorkItem.document(bytes, owner: expected, relay: endpoint.monitor.relay,
                                    name: primary ? "First" : "Work", next: through + 1, have: through, count: 0) != nil,
                  endpoint.keys.current?.publicKey.hex == expected.scope.device,
                  let journal = try? endpoint.chat.assistantJournal(expected), journal.owner == expected,
                  journal.pending == nil, journal.attempts.isEmpty, journal.deferred == nil,
                  journal.computer == offer.main, journal.identity == (primary ? request.operation.target : binding.target),
                  case .value(let original) = endpoint.chat.rows(of: offer.main.hex), original.isEmpty,
                  case .value(let other) = endpoint.chat.rows(of: key.hex), other == (primary ? [] : rows)
            else {
                diagnostic?.pin(primary ? "Keyed stage 161" : "Keyed stage 162")
                return false
            }
            if primary {
                var saved = AssistantJournal(owner: expected)
                if publication == .nextRevision, journal.receipt != creationReceipt {
                    diagnostic?.pin("Keyed stage 163")
                    return false
                }
                guard let receipt = journal.receipt, request.applied(receipt),
                      WorkRoster(request: request, created: receipt).accepts(directory, resolved: binding.target,
                                                                            publication: publication),
                      (try? saved.observe(directory)) != nil else {
                    diagnostic?.pin("Keyed stage 164")
                    return false
                }
                saved.receipt = receipt
                guard saved == journal else {
                    diagnostic?.pin("Keyed stage 165")
                    return false
                }
            } else {
                guard journal.receipt == nil else {
                    diagnostic?.pin("Keyed stage 166")
                    return false
                }
                // Work is bound by the redeemed identity and picker alone.
                if publication == .nextRevision, journal.revision != 0 || journal.roster != nil {
                    diagnostic?.pin("Keyed stage 167")
                    return false
                }
            }
        }
        return clock.now < stopBy
    }
}

extension ComputerLoopbackTests {
    /// Select alone. Both ephemeral bundle files must pass validation before
    /// either endpoint can start. Keep both relays open until the phone closes.
    @MainActor
    func testComputerLoopbackWorkChat() async {
        guard let offer = LoopbackOffer.injected(),
              let bytes = LoopbackOffer.fixture(.work),
              let pin = WorkPin(bytes, beside: offer.relay),
              let cache = NoUpdateCache(suiteName: UUID().uuidString),
              let run = try? WorkRun(offer: offer, pin: pin, cache: cache) else {
            return XCTFail("Joined loopback prerequisites refused")
        }
        do { try await run.exercise() }
        catch { XCTFail((run.problem ?? (error as? WorkFailure) ?? .evidence).reason) }
        let drained = await run.stop()
        XCTAssertTrue(drained, "Joined loopback teardown incomplete")
    }

    /// Select alone with the same two private fixtures as WorkChat. First
    /// returns an unkeyed Work at R+1, optionally off then reachable at R+1.
    /// Both enrollment halves attest R+1. After redemption, answer First's
    /// directory and picker probes with the newly keyed roster at R+2 and
    /// the original picker. Work answers its own state and picker in parallel.
    @MainActor
    func testComputerLoopbackWorkKeyed() async {
        await runKeyed(requireRepeat: false)
    }

    /// Select alone with host-management-wire-work-repeat. First must
    /// answer exactly one automatic retransmission while creation is pending.
    @MainActor
    func testComputerLoopbackWorkKeyedRepeat() async {
        await runKeyed(requireRepeat: true)
    }

    @MainActor
    private func runKeyed(requireRepeat: Bool) async {
        let diagnostic = KeyedFailure()
        guard let offer = LoopbackOffer.injected(),
              let bytes = LoopbackOffer.fixture(.work),
              let pin = WorkPin(bytes, beside: offer.relay),
              let cache = NoUpdateCache(suiteName: UUID().uuidString),
              let run = try? WorkRun(offer: offer, pin: pin, cache: cache, publication: .nextRevision,
                                     diagnostic: diagnostic, requireRepeat: requireRepeat) else {
            diagnostic.report(or: "Keyed stage 100")
            return XCTFail("Keyed loopback prerequisites refused")
        }
        do { try await run.exercise() }
        catch {
            XCTFail((run.problem ?? (error as? WorkFailure) ?? .evidence).reason)
            diagnostic.report(or: "Keyed stage 198")
            if let detail = run.takeDrainFailure() { XCTFail(detail) }
        }
        let drained = await run.stop()
        if !drained { diagnostic.report(or: "Keyed stage 199") }
        XCTAssertTrue(drained, "Keyed loopback teardown incomplete")
    }
}
#endif
#endif
