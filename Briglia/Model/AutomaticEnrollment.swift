import BrigliaLink
import Foundation

/// Only the two hosts exchange the grant. The router sees the device of
/// a pending transport solely to withdraw that exact request on removal.
protocol EnrollmentPeer: AssistantLink {
    @MainActor var enrollmentLive: Bool { get }
    @MainActor var enrollmentVacant: Bool { get }
    /// (A computer's first assistant) the others that were connected since
    /// the computer was scanned, by key. Nil: not known now.
    @MainActor var connectedAssistants: Set<String>? { get }
    /// Adds one, for as long as this pairing lasts.
    @MainActor func noteConnected(_ assistant: AssistantIdentity, computer: LinkPublicKey, device: String)
    /// What is in the composer becomes "Not sent" in the chat.
    @MainActor func keepDraft() async -> Bool
    @MainActor var pendingEnrollmentDevice: String? { get }
    @MainActor func withdrawEnrollment(device: String)
    @MainActor func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                             to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool
}

extension EnrollmentPeer where Self: AssistantEnrollmentEndpoint {
    @MainActor var connectedAssistants: Set<String>? { enrollmentFront?.snapshot.connectedAssistants }

    @MainActor func noteConnected(_ assistant: AssistantIdentity, computer: LinkPublicKey, device: String) {
        enrollmentFront?.onHost { host in await host.noteConnected(assistant, computer: computer, device: device) }
    }

    @MainActor func keepDraft() async -> Bool { await enrollmentFront?.keepDraft() ?? false }
}

/// Gives every assistant of a scanned computer its chat, one at a time in
/// the order of the computer's list. One that is off, busy or refuses waits
/// for its own next turn and never holds up the others. One that was
/// connected and no longer is was ended by somebody: it stays away until its
/// computer is scanned again, and then goes on in its chat if that was kept.
///
/// Main-thread state owned by one router. Only negative evidence and retry
/// times survive a reading. Every attempt starts from a fresh router scan.
final class AutomaticEnrollment {
    typealias Target = AssistantLinkRouter.Target
    typealias Wake = @MainActor (Int64, @escaping @MainActor () async -> Void) -> () -> Void

    @MainActor static func timer(after seconds: Int64, fire: @escaping @MainActor () async -> Void) -> () -> Void {
        let task = Task { @MainActor in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
            if !Task.isCancelled { await fire() }
        }
        return { task.cancel() }
    }

    struct Reading {
        let main: Target
        let access: AssistantDesk.Access
        let directory: ComputerDirectory
        let enrolling: AssistantIdentity?
        let refreshing: Bool
        let stale: Bool
    }

    final class Request {
        let main: Target
        let access: AssistantDesk.Access
        let directory: ComputerDirectory
        let target: AssistantIdentity
        let intent = EnrollmentIntent()
        var firstKey: Bool { target.key == nil }
        var key: LinkPublicKey? { target.key ?? resolution?.target.key }
        fileprivate(set) var resolution: AssistantOperationResult?
        // ChatFront checks the selection before and after the queue drain,
        // then once more after redemption. Only that last check may see
        // the pinned receipt without the directory.
        enum Phase { case resolving, selected, draining, redeeming }
        var phase = Phase.resolving
        fileprivate var pinned = false
        fileprivate var pinVisible = false
        var device: String?
        var checkSelection: (@MainActor () -> Bool)?

        init(_ reading: Reading, target: AssistantIdentity) {
            main = reading.main
            access = reading.access
            directory = reading.directory
            self.target = target
        }

        func matches(_ reading: Reading) -> Bool {
            !reading.stale && reading.main == main && reading.access == access && reading.directory.revision == directory.revision &&
                (reading.enrolling == nil || reading.enrolling == target) &&
                (!firstKey || (!pinned && reading.directory == directory)) &&
                reading.directory.entries.contains { $0.identity == target && Self.reachable($0) }
        }

        static func reachable(_ row: ComputerDirectory.Entry) -> Bool {
            !row.identity.isMain && (row.state == .free || row.state == .working)
        }
    }

    /// Which assistant it is: never its name, and not its key, which it may
    /// not have yet. One created again under the same name is another one.
    private struct Member: Hashable {
        let computer, id, generation: String

        init(_ computer: String, _ identity: AssistantIdentity) {
            self.computer = computer
            id = identity.id
            generation = identity.generation
        }
    }

    private struct Handoff {
        let main: Target
        let member: Member
        let reportBy: Int64
        var cancelled: Bool
        var device: String?
        var withdrawing = false
    }

    private struct Delay {
        var seconds: Int64 = 0
        var until: Int64 = 0

        mutating func failed(at now: Int64) {
            seconds = min(300, max(5, seconds * 2))
            until = now + seconds
        }
    }

    /// When a computer is asked for its list again. If that should change
    /// `soon`: 2, 4, 8, 16 and 30 s after the last news from it, then ever
    /// more rarely. Otherwise only the rare questions.
    private struct Question {
        private static let pauses = AssistantDesk.pauses
        let soon: Bool
        private(set) var until: Int64
        private var pause: Int

        init(soon: Bool, at now: Int64) {
            self.soon = soon
            pause = soon ? 0 : 5
            until = now + Self.pauses[pause]
        }

        mutating func asked(at now: Int64) {
            pause = min(pause + 1, Self.pauses.count - 1)
            until = now + Self.pauses[pause]
        }
    }

    private var wake: Wake?
    private var alarm: (id: UUID, at: Int64, cancel: () -> Void)?
    private var running = false
    private var lastMain: String?
    private var firstKeys = false
    private var lastExtra: [String: Member] = [:]
    private var retry: [Member: Delay] = [:]
    private var refresh: [String: Question] = [:]
    /// The newest revision each computer has mentioned, in a list or in an
    /// answer.
    private var news: [String: Int64] = [:]
    private var recovery = Delay()
    private var farewell = Delay()
    private var leaving = false
    private var pending: [LinkPublicKey: Handoff] = [:]
    private var removed: Set<LinkPublicKey> = []
    private var unpairing: [UUID: Target] = [:]
    private var revoked: [String: Set<String>] = [:]
    /// The computer refused to connect an assistant for a phone it said it
    /// had removed: nothing more is asked until it sends a newer list.
    private var refused: [String: (pairing: String, revision: Int64)] = [:]
    private var devices: [String: String] = [:]
    private var previous: [String: (directory: ComputerDirectory, identities: [AssistantIdentity])] = [:]
    private var bindings: [LinkPublicKey: (computer: String, identity: AssistantIdentity)] = [:]
    private var paused: Set<String> = []
    private(set) var current: Request?

    var enabled: Bool { wake != nil }

    func start(_ wake: @escaping Wake, firstKeys: Bool) {
        guard self.wake == nil else { return }
        self.firstKeys = firstKeys
        self.wake = wake
    }

    func owns(_ slot: LinkSlot) -> Bool {
        guard let key = slot.assistant else { return false }
        return current?.key == key || pending[key] != nil
    }

    func removedAutomatically(_ slot: LinkSlot) -> Bool {
        guard let key = slot.assistant else { return false }
        return removed.contains(key)
    }

    /// The app came to the front: nobody waits out a long pause.
    func askSoon() { refresh = [:] }

    func forget(_ target: Target) {
        revoked[target.assistant, default: []].insert(target.pairing)
        cancelRelated(to: target.assistant)
    }

    func removing(_ target: Target, tag: UUID) {
        unpairing[tag] = target
        cancelRelated(to: target.assistant)
    }

    private func cancelRelated(to id: String) {
        guard let current else { return }
        let computer = current.main.assistant
        if computer == id || current.key?.hex == id || previous[computer]?.identities.contains(where: { $0.key?.hex == id }) == true {
            current.intent.cancel()
        }
    }

    /// Reject contradictions across readings as well as collisions between
    /// simultaneous directories. A missing key may become known later, and
    /// only a newer list can give an assistant another key: its phone link
    /// was reset on the computer.
    private func consistent(_ directory: ComputerDirectory) -> Bool {
        let id = directory.computer.hex
        let identities = directory.entries.map(\.identity)
        if let old = previous[id] {
            guard old.directory.revision <= directory.revision, old.identities.first == identities.first,
                  old.directory.revision != directory.revision || old.identities == identities else { return false }
        }
        for identity in identities {
            guard let key = identity.key else { continue }
            if let bound = bindings[key], bound.computer != id || bound.identity != identity { return false }
            if bindings.values.contains(where: {
                $0.computer == id && $0.identity.generation == identity.generation && $0.identity.id != identity.id
            }) { return false }
        }
        previous[id] = (directory, identities)
        for identity in identities {
            guard let key = identity.key else { continue }
            bindings = bindings.filter { $0.key == key || Member($0.value.computer, $0.value.identity) != Member(id, identity) }
            bindings[key] = (id, identity)
        }
        return true
    }

    @MainActor
    private func readings(_ router: AssistantLinkRouter) -> [Reading] {
        var readings: [Reading] = []
        var removing = Set<String>()
        var claims: [LinkPublicKey: Set<String>] = [:]
        paused = []
        current?.pinVisible = false
        for row in router.assistants {
            let id = row.id
            if row.state.isDisconnected, let old = devices.removeValue(forKey: id) {
                revoked[id, default: []].insert(old)
            }
            guard let main = router.capture(id), let peer = router.activeLink(for: main) as? EnrollmentPeer else { continue }
            if revoked[id]?.contains(main.pairing) != true {
                if let old = devices[id], old != main.pairing { revoked[id, default: []].insert(old) }
                if devices[id] != main.pairing { refresh[id] = nil }
                devices[id] = main.pairing
            }
            let presses = peer.remote(for: id)?.presses ?? []
            for press in presses {
                guard case .command(.unpair) = press.ask else { continue }
                unpairing[press.id] = nil
                if press.outcome == .waiting || press.outcome == .unsure { removing.insert(id) }
            }
            if revoked[id]?.contains(main.pairing) == true { removing.insert(id) }
            guard let report = router.assistantOperations(for: id), let access = report.access,
                  access.owner.pairing > 0, peer.enrollmentLive else { continue }
            if report.enrollmentResult?.code == .revoked {
                refused[id] = (main.pairing, max(news[id] ?? 0, report.directory?.revision ?? 0))
            } else if let old = refused[id], old.pairing != main.pairing || report.directory?.revision ?? 0 > old.revision {
                refused[id] = nil
            }
            if report.revoked || refused[id] != nil { removing.insert(id) }
            let answers = [report.receipt, report.enrollmentResult].compactMap { $0 }.filter { $0.computer.hex == id }
            if let newest = (answers.map(\.revision) + [report.directory?.revision]).compactMap({ $0 }).max(),
               newest > news[id] ?? -1 {
                news[id] = newest
                refresh[id] = nil
            }
            if let context = report.picker?.context, let key = context.target.key, key.hex == id {
                claims[key, default: []].insert(context.computer.hex)
                if let request = current, request.firstKey, request.key == key,
                   context.target != request.resolution?.target { request.intent.cancel() }
            }
            if let request = current, request.firstKey, let key = request.key,
               let receipt = report.enrollmentResult, receipt.code == .applied, receipt.target.key == key,
               receipt != request.resolution { request.intent.cancel() }
            // Startup exclusions have no presentation token. Re-evaluate
            // them for scheduling, direct requests and in-flight transfers.
            guard router.permitsEnrollment(from: id) else {
                paused.insert(id)
                continue
            }
            if let request = current, request.firstKey, request.main == main {
                guard eligible(report, peer: peer), !router.isSubmitting(on: id),
                      !row.state.isOffline, row.state != .connecting, row.state != .unknown,
                      report.access == request.access, report.pending == nil,
                      report.picker.map({ $0.context.computer.hex == id &&
                          $0.context.target == request.directory.entries[0].identity }) ?? true,
                      (report.receipt?.revision ?? 0) <= request.directory.revision,
                      report.receipt.map({ $0.computer.hex == id }) ?? true else {
                    request.intent.cancel()
                    continue
                }
                if let result = request.resolution {
                    guard report.enrollmentResult == result else { request.intent.cancel(); continue }
                    if report.directory == nil, report.enrolling == nil, request.phase == .redeeming {
                        request.pinned = true
                        request.pinVisible = true
                        continue
                    }
                    guard report.enrolling == request.target else { request.intent.cancel(); continue }
                }
            }
            guard let directory = report.directory else {
                // The computer did not repeat its list, perhaps because it
                // was busy. Ask again if the list has changed since or
                // somebody in it still waits.
                if firstKeys, !report.refreshing, report.pending == nil, !router.isSubmitting(on: id),
                   !row.state.isOffline, let old = previous[id] ?? report.known.map({ (directory: $0, identities: $0.entries.map(\.identity)) }),
                   news[id] ?? 0 > old.directory.revision || old.identities.contains(where: { waits($0, for: main, router) }) {
                    readings.append(Reading(main: main, access: access, directory: old.directory,
                                            enrolling: report.enrolling, refreshing: false, stale: true))
                }
                continue
            }
            guard directory.computer.hex == id, let first = directory.entries.first, first.identity.isMain,
                  first.identity.key == directory.computer else { continue }
            for entry in directory.entries {
                if let key = entry.identity.key { claims[key, default: []].insert(id) }
            }
            if let context = report.picker?.context,
               context.computer != directory.computer || context.target != first.identity {
                paused.insert(id)
                continue
            }
            if report.pending?.action.kind == .delete { paused.insert(id) }
            guard !router.isSubmitting(on: id), !row.state.isOffline, row.state != .connecting,
                  !firstKeys || row.state != .unknown,
                  first.state == .free || first.state == .working,
                  report.pending == nil else { continue }
            let code = report.enrollmentResult?.code
            let results = [report.receipt, report.enrollmentResult].compactMap { $0 }
            let behind = results.contains { ($0.revision ?? 0) > directory.revision }
            let stale = code == .stale || code == .conflict || (firstKeys && (behind || superseded(directory)))
            guard results.allSatisfy({ $0.computer == directory.computer }),
                  (firstKeys && stale) || (!behind && consistent(directory)) else {
                paused.insert(id)
                continue
            }
            readings.append(Reading(main: main, access: access, directory: directory,
                                    enrolling: report.enrolling, refreshing: report.refreshing,
                                    stale: stale))
        }
        unpairing = unpairing.filter {
            router.mayHold($0.value.assistant) || router.capture($0.value.assistant) == $0.value
        }
        removing.formUnion(unpairing.values.map(\.assistant))
        paused.formUnion(removing)
        for id in removing {
            if let key = try? LinkPublicKey(hex: id), let binding = bindings[key] { paused.insert(binding.computer) }
            if let context = router.assistantOperations(for: id)?.picker?.context, context.target.key?.hex == id {
                paused.insert(context.computer.hex)
            }
        }
        for owners in claims.values where owners.count > 1 { paused.formUnion(owners) }
        paused.formUnion(Set(previous.keys).union(readings.map(\.main.assistant)).filter { router.isRemoving($0) })
        // A provisional claim may cancel this exchange only. Never let a
        // failed resolution withdraw another row's pending transport.
        if let request = current, request.firstKey, let key = request.key {
            let keys = request.directory.entries.compactMap { $0.identity.key } + [key]
            if keys.contains(where: { claims[$0]?.contains(where: { $0 != request.main.assistant }) == true }) {
                request.intent.cancel()
            }
        }
        return readings.filter { !paused.contains($0.main.assistant) }
    }

    // A prior, unresolved publication can race rediscovery. It cannot
    // supersede a proven key or withdraw that key's pending device.
    private func superseded(_ directory: ComputerDirectory) -> Bool {
        let id = directory.computer.hex
        if (previous[id]?.directory.revision ?? 0) > directory.revision { return true }
        return directory.entries.contains { row in
            row.identity.key == nil && bindings.values.contains {
                $0.computer == id && $0.identity.generation == row.identity.generation
            }
        }
    }

    /// The computer's pairing keeps which of its assistants were connected
    /// since the scan, however each of them got its connection.
    @MainActor
    private func noteConnected(_ router: AssistantLinkRouter) {
        for row in router.assistants where !row.state.isDisconnected {
            guard let main = router.capture(row.id), let peer = router.activeLink(for: main) as? EnrollmentPeer,
                  let noted = peer.connectedAssistants, let report = router.assistantOperations(for: row.id),
                  let list = report.directory ?? report.known, list.computer.hex == row.id else { continue }
            for identity in list.entries.map(\.identity) where !identity.isMain {
                guard let id = identity.key?.hex, !noted.contains(id), router.capture(id) != nil else { continue }
                peer.noteConnected(identity, computer: list.computer, device: main.pairing)
            }
        }
    }

    /// Connected here, named by an earlier list of its computer and not by
    /// the newest one: it was deleted there. Only a list that was just
    /// answered counts. It always has a higher number than the earlier one:
    /// the journal takes no lower one, and no other list under the same.
    /// One whose key is missing or another one is still there.
    ///
    /// The list doesn't say who deleted it, or whether anybody did: settings
    /// from an older backup don't have it either. Its chat goes with it
    /// (true) only when this phone asked for exactly that, as its page says,
    /// and the computer answered that it was done. Until then it waits.
    @MainActor
    private func deleted(_ router: AssistantLinkRouter) -> (Target, ComputerRemovalEndpoint, Bool)? {
        for row in router.assistants where !row.state.isDisconnected && !router.isRemoving(row.id) {
            guard let main = router.capture(row.id), let peer = router.activeLink(for: main) as? EnrollmentPeer,
                  let noted = peer.connectedAssistants, let list = router.assistantOperations(for: row.id)?.directory,
                  list.computer.hex == row.id, news[row.id] ?? 0 <= list.revision else { continue }
            for id in noted.sorted() where !router.isRemoving(id) {
                guard let target = router.capture(id), let link = router.removalLink(for: id),
                      let report = router.assistantOperations(for: id),
                      report.computer == list.computer, let identity = report.identity, identity.key?.hex == id,
                      !list.entries.contains(where: {
                          $0.identity.key == identity.key || Member(row.id, $0.identity) == Member(row.id, identity)
                      }) else { continue }
                let own = router.assistantOperations(for: row.id)
                if let asked = own?.pending, asked.action.kind == .delete, asked.target == identity { continue }
                let answer = own?.receipt
                return (target, link, answer?.kind == .delete && answer?.code == .applied && answer?.target == identity)
            }
        }
        return nil
    }

    /// A deleted assistant never says goodbye. Its connection ends here, as
    /// with "Forget", one at a time; its chat stays, with what was still in
    /// the composer, unless it was deleted here. Gives the time of the next
    /// attempt if it couldn't be done.
    @MainActor
    private func endDeleted(_ router: AssistantLinkRouter, now: Int64) -> Int64? {
        guard !leaving, let (target, link, erase) = deleted(router) else { return nil }
        guard farewell.until <= now else { return farewell.until }
        leaving = true
        Task { @MainActor [weak self, weak router] in
            guard let self, let router else { return }
            var kept = true
            if !erase { kept = await (link as? EnrollmentPeer)?.keepDraft() ?? true }
            let done = kept ? await router.remove(.init(target, erase: erase), through: link) : false
            self.leaving = false
            if done { self.farewell = Delay() } else { self.farewell.failed(at: router.enrollmentTime) }
            self.update(router, now: router.enrollmentTime)
        }
        return nil
    }

    /// Not connected since its computer was scanned, and without a request
    /// for it under way.
    @MainActor
    private func waits(_ identity: AssistantIdentity, for main: Target, _ router: AssistantLinkRouter) -> Bool {
        guard !identity.isMain, let peer = router.activeLink(for: main) as? EnrollmentPeer,
              let noted = peer.connectedAssistants else { return false }
        guard let key = identity.key else { return true }
        guard !noted.contains(key.hex) else { return false }
        let rows = router.assistants.filter { $0.id == key.hex }
        guard pending[key] == nil, !router.isRemoving(key.hex), rows.allSatisfy(\.state.isDisconnected) else { return false }
        // Without a place of its own, its chat is one the first place keeps.
        guard let link = router.destination(key) else { return rows.isEmpty }
        return link.pairingRemoved == nil
    }

    @MainActor
    private func eligible(_ report: AssistantDesk.Report, peer: EnrollmentPeer) -> Bool {
        guard let owner = report.access?.owner, owner.scope.wipe >= 0,
              owner.scope.device != owner.scope.assistant,
              (try? LinkPublicKey(hex: owner.scope.device))?.hex == owner.scope.device,
              !report.retryable, peer.pairing == nil,
              peer.pendingEnrollmentDevice == nil, peer.pairingRemoved == nil else { return false }
        // Any list is newer than the answer to the user's last change.
        let code = report.enrollmentResult?.code
        return code != .stale && code != .conflict && !report.revoked
    }

    /// Can this computer be asked now for the key of an assistant that has
    /// none yet?
    @MainActor
    private func canIssue(_ reading: Reading, router: AssistantLinkRouter) -> Bool {
        guard firstKeys, let peer = router.activeLink(for: reading.main) as? EnrollmentPeer,
              let report = router.assistantOperations(for: reading.main.assistant) else { return false }
        return eligible(report, peer: peer) && router.canIssueFirstKey(from: reading.main)
    }

    @MainActor
    func begin(_ target: AssistantIdentity, access: AssistantDesk.Access, router: AssistantLinkRouter) -> Request? {
        guard current == nil, router.enrollmentReady, !router.mayHold(target.key?.hex),
              let reading = readings(router).first(where: { $0.access == access }),
              !reading.stale, reading.enrolling == nil, waits(target, for: reading.main, router),
              reading.directory.entries.contains(where: { $0.identity == target && Request.reachable($0) }),
              target.key != nil || canIssue(reading, router: router) else { return nil }
        let request = Request(reading, target: target)
        current = request
        return request
    }

    @MainActor
    func resolve(_ result: AssistantOperationResult, for request: Request, router: AssistantLinkRouter) -> Bool {
        guard request.firstKey, request.resolution == nil, result.kind == .enroll, result.code == .applied,
              result.computer == request.directory.computer, result.revision == request.directory.revision,
              result.target.id == request.target.id, result.target.generation == request.target.generation,
              let key = result.target.key, key.hex != request.main.pairing,
              !request.directory.entries.contains(where: { $0.identity.key == key }),
              valid(request, router: router) else { return false }
        request.resolution = result
        return valid(request, router: router)
    }

    @MainActor
    func valid(_ request: Request, router: AssistantLinkRouter) -> Bool {
        guard !Task.isCancelled, !request.intent.cancelled, current === request else { return false }
        return valid(request, router: router, live: readings(router))
    }

    @MainActor
    private func valid(_ request: Request, router: AssistantLinkRouter, live: [Reading]) -> Bool {
        let id = request.main.assistant
        guard router.ready(for: request),
              live.contains(where: request.matches) || (request.pinVisible && !paused.contains(id)),
              !request.firstKey || router.canIssueFirstKey(from: request.main),
              request.checkSelection?() != false else { return false }
        if request.firstKey, let target = request.resolution?.target, let key = target.key {
            guard bindings[key] == nil, !paused.contains(key.hex),
                  request.phase == .redeeming || waits(target, for: request.main, router) else { return false }
        }
        return !request.intent.cancelled
    }

    @MainActor
    func finish(_ request: Request, transferred: Bool, router: AssistantLinkRouter, now: Int64) {
        guard current === request else { return }
        let cancelled = request.intent.cancelled || Task.isCancelled
        let id = request.main.assistant
        let target = request.resolution?.target ?? request.target
        let member = Member(id, target)
        if transferred, let key = target.key {
            if request.firstKey, !cancelled, let old = previous[id],
               old.directory.revision == request.directory.revision,
               old.identities == request.directory.entries.map(\.identity) {
                // Negative evidence only. Allow exactly the pinned key at
                // this revision, or a later publication of this binding.
                previous[id] = (old.directory, old.identities.map { $0 == request.target ? target : $0 })
                bindings[key] = (id, target)
            }
            pending[key] = Handoff(main: request.main, member: member, reportBy: now + 15,
                                   cancelled: cancelled, device: request.device)
        }
        // Its next turn comes later each time, whatever went wrong. Until
        // then the others have theirs. A connection clears this again.
        retry[member, default: Delay()].failed(at: now)
        request.intent.cancel()
        request.checkSelection = nil
        current = nil
        update(router, now: now)
    }

    /// A positive pairing ends observation. Losing the main's connection
    /// alone doesn't withdraw a transport already handed to the other host.
    @MainActor
    private func observe(_ router: AssistantLinkRouter, now: Int64) -> Int64? {
        var deadline: Int64?
        removed = removed.filter { router.destination($0)?.pairingRemoved != nil }
        for (key, var item) in pending {
            let id = item.main.assistant
            let changed = !router.mayHold(id) && router.pairingID(for: id) != item.main.pairing
            let replaced = previous[id]?.identities.contains { Member(id, $0) == item.member } == false
            if changed || replaced || paused.contains(id) {
                item.cancelled = true
                pending[key] = item
            }
            guard let link = router.destination(key), link.stateKnown else { continue }
            if router.capture(key.hex) != nil || link.pairingRemoved != nil {
                if link.pairingRemoved != nil { removed.insert(key) }
                pending[key] = nil
                retry[item.member] = nil
                continue
            }
            guard router.permitsEnrollment(from: id) else { continue }
            guard let device = link.pendingEnrollmentDevice, let wait = link.pairing else {
                if item.device != nil || now >= item.reportBy {
                    pending[key] = nil
                    retry[item.member, default: Delay()].failed(at: now)
                } else {
                    deadline = min(deadline ?? item.reportBy, item.reportBy)
                }
                continue
            }
            if let old = item.device, old != device {
                pending[key] = nil
                continue
            }
            item.device = device
            let expiry = Int64(wait.expires.timeIntervalSince1970)
            let cancel = item.cancelled || (expiry <= now && !router.enrollmentSuspended)
            let withdraw = cancel && !item.withdrawing
            item.withdrawing = item.withdrawing || cancel
            pending[key] = item
            if withdraw { link.withdrawEnrollment(device: device) }
            if !item.withdrawing { deadline = min(deadline ?? expiry, expiry) }
        }
        return deadline
    }

    private enum Work {
        case recover
        case refresh(Reading)
        case enroll(Reading, AssistantIdentity)
    }

    /// Keep a cursor at each level. An unreachable extra or a failed
    /// operation cannot monopolize either its own computer or the router.
    private func rotated<T>(_ values: [T], after matches: (T) -> Bool) -> [T] {
        guard let index = values.firstIndex(where: matches) else { return values }
        return Array(values.dropFirst(index + 1)) + Array(values.prefix(index + 1))
    }

    @MainActor
    private func next(_ router: AssistantLinkRouter, _ readings: [Reading], now: Int64,
                      deadline: inout Int64?) -> Work? {
        func due(_ date: Int64) -> Bool {
            if date <= now { return true }
            deadline = min(deadline ?? date, date)
            return false
        }
        // One that can't be opened is tried again without holding up others.
        if !router.needsCatalogRecovery { recovery = Delay() }
        else if due(recovery.until) { return .recover }
        guard router.enrollmentReady else { return nil }
        for reading in rotated(readings, after: { $0.main.assistant == lastMain }) where reading.enrolling == nil {
            let id = reading.main.assistant
            let rows = reading.stale ? [] : reading.directory.entries
            let issues = canIssue(reading, router: router)
            var incomplete = reading.stale
            // The list is not the newest, or shows somebody who is starting.
            var soon = reading.stale
            for row in rotated(rows, after: { Member(id, $0.identity) == lastExtra[id] })
                where waits(row.identity, for: reading.main, router) && !router.mayHold(row.identity.key?.hex) {
                let member = Member(id, row.identity)
                // Once it runs again, it need not wait out an old refusal.
                if row.state == .off || row.state == .failed { retry[member] = nil }
                guard Request.reachable(row), row.identity.key != nil || issues else {
                    incomplete = true
                    soon = soon || row.state == .unknown || row.identity.key == nil
                    continue
                }
                if due(retry[member]?.until ?? 0) { return .enroll(reading, row.identity) }
            }
            // The computer normally says itself when something changes. A
            // known main may also have an offline row for a while.
            if incomplete && !reading.refreshing {
                let question = refresh[id].flatMap { $0.soon == soon ? $0 : nil } ?? Question(soon: soon, at: now)
                refresh[id] = question
                if due(question.until) { return .refresh(reading) }
            } else if !incomplete { refresh[id] = nil }
        }
        return nil
    }

    @MainActor
    func update(_ router: AssistantLinkRouter, now: Int64) {
        guard enabled || current != nil || !pending.isEmpty else { return }
        noteConnected(router)
        let live = readings(router)
        if let current, !valid(current, router: router, live: live) { current.intent.cancel() }
        var deadline = observe(router, now: now)
        if enabled, !running, current == nil, !router.enrollmentSuspended,
           next(router, live, now: now, deadline: &deadline) != nil { deadline = now }
        if enabled, let again = endDeleted(router, now: now) { deadline = min(deadline ?? again, again) }
        if router.enrollmentSuspended || running { deadline = nil }
        schedule(deadline, router: router, now: now)
    }

    @MainActor
    private func schedule(_ deadline: Int64?, router: AssistantLinkRouter, now: Int64) {
        guard deadline != alarm?.at else { return }
        alarm?.cancel()
        alarm = nil
        guard let deadline, let wake else { return }
        let id = UUID()
        let cancel = wake(max(0, deadline - now)) { [weak self, weak router] in
            guard let self, let router, self.alarm?.id == id else { return }
            self.alarm = nil
            await self.step(router)
        }
        alarm = (id, deadline, cancel)
    }

    @MainActor
    private func step(_ router: AssistantLinkRouter) async {
        guard !running, !Task.isCancelled, !router.enrollmentSuspended else { return }
        running = true
        defer {
            running = false
            update(router, now: router.enrollmentTime)
            // A removal waits for the answer of one that was on its way.
            router.removals.advance(router)
        }
        let now = router.enrollmentTime
        // Expiry can synchronously publish a new link report.
        update(router, now: now)
        let live = readings(router)
        var deadline: Int64?
        guard current == nil, let work = next(router, live, now: now, deadline: &deadline) else { return }
        switch work {
        case .recover:
            recovery.failed(at: now)
            router.recover()
        case .refresh(let reading):
            lastMain = reading.main.assistant
            refresh[reading.main.assistant]?.asked(at: now)
            guard router.capture(reading.main.assistant) == reading.main else { return }
            _ = await router.assistantIntent(.refresh, using: reading.access)
        case .enroll(let reading, let target):
            let id = reading.main.assistant
            lastMain = id
            lastExtra[id] = Member(id, target)
            _ = await router.enrollAssistant(target, using: reading.access)
        }
    }
}
