import BrigliaLink
import XCTest

/// Only synthetic phones and the in-process relay and peer. Observe the
/// peer's normal registrations and the host's public state. No tap on the
/// address path, real service, authorization request or running timer.
final class PushDistributionTests: XCTestCase {
    private static let service = PushService.parse(address: "https://example.invalid", environment: "sandbox")!
    private static let first = Data(repeating: 1, count: 32)
    private static let second = Data(repeating: 2, count: 32)

    private struct Phone: Sendable {
        let world: TestWorld
        let host: PhoneHost
        var snapshot: PhoneHost.Snapshot { get async { await host.snapshot() } }
    }

    private struct Member: Sendable {
        let phone: Phone
        let front: ChatFront
        let scope: ChatScope

        static func paired(legacy: Bool = false) async throws -> Self {
            let world = TestWorld(clock: ManualClock())
            let offer = try world.offer()
            var configuration = PhoneHost.Configuration()
            configuration.runsTicker = false
            if !legacy { configuration.slot = .additional(try PairingOffer(payload: offer).assistant) }
            let front = ChatFront(hop: { _ in }) { report in
                PhoneHost(keys: MemoryKeyStore(), storage: MemoryLinkStorage(disk: MemoryDisk()), chat: PushChat(),
                          factory: world.factory, clock: world.clock, configuration: configuration, report: report)
            }
            let phone = Phone(world: world, host: front.host)
            await phone.host.start()
            try await phone.host.pair(payload: offer)
            var checks = Checks()
            await checks.eventually("synthetic pairing ready") { await phone.snapshot.reconciled }
            try checks.done()
            let snapshot = await phone.snapshot
            return Self(phone: phone, front: front, scope: try XCTUnwrap(snapshot.scope))
        }

        /// A barrier behind every delivery submitted so far on this front.
        func drain() async -> PhoneHost.Snapshot {
            await withCheckedContinuation { done in
                front.onHost { host in done.resume(returning: await host.snapshot()) }
            }
        }

        func registered(_ count: Int, _ checks: inout Checks) async {
            await checks.eventually("peer received registration and host settled") {
                await phone.host.tick()
                phone.world.tickAssistants()
                let state = await phone.snapshot
                return state.push == "registered" && phone.world.pushRegistrations.count == count
            }
            let state = await drain()
            checks.equal(state.counted["pushAsked"], count)
            checks.isTrue(phone.world.pushRegistrations.allSatisfy { $0.device == scope.device })
        }
    }

    private final class Fixture {
        let hosts = PushHosts()
        let clock = DateClock()
        let worker = FakeWorker()
        let store = MemoryEnrollmentStore()
        lazy var enrollment = PushEnrollment(service: PushDistributionTests.service, worker: worker, store: store,
                                             now: { [clock] in clock.now }, sink: hosts.sink)

        func answer(_ name: String, lifetime: TimeInterval = 60 * 86_400) -> PushWorkerAnswer {
            .enrolled(capability: name, expires: clock.now.addingTimeInterval(lifetime))
        }

        func enroll() async throws {
            worker.registerAnswers = [.accepted]
            worker.confirmAnswers = [answer("first")]
            await enrollment.tokenArrived(PushDistributionTests.first, order: 1)
            guard await enrollment.nonceArrived("first") else { throw TestFailure.injected }
        }
    }

    @MainActor
    func testLateJoinsAtEightAndSixteenUseOneEnrollment() async throws {
        var checks = Checks()
        let fixture = Fixture()
        try await fixture.enroll()
        var members: [Member] = []
        for count in [8, 16] {
            while members.count < count {
                let member = try await Member.paired(legacy: members.isEmpty)
                members.append(member)
                checks.isTrue(fixture.hosts.update(member.front, scope: member.scope))
                checks.isFalse(fixture.hosts.update(member.front, scope: member.scope))
            }
            await fixture.enrollment.refreshHosts()
            await fixture.enrollment.refreshHosts()
            for member in members {
                await member.registered(1, &checks)
                checks.isTrue(member.phone.world.pushRegistrations.first?.capability == "first")
            }
            checks.equal(fixture.worker.registered.count, 1)
            checks.equal(fixture.worker.confirmed.count, 1)
        }
        for member in members { await member.phone.host.stop() }
        try checks.done()
    }

    @MainActor
    func testNoAddressDuringFailureThenOneRetryForExistingAndJoiningHost() async throws {
        var checks = Checks()
        let fixture = Fixture()
        let first = try await Member.paired()
        let next = try await Member.paired()
        checks.isTrue(fixture.hosts.update(first.front, scope: first.scope))
        fixture.worker.registerAnswers = [.unavailable, .accepted]
        fixture.worker.confirmAnswers = [fixture.answer("recovered")]
        await fixture.enrollment.tokenArrived(Self.first)
        checks.isTrue(fixture.hosts.update(next.front, scope: next.scope))
        fixture.clock.pass(59)
        await fixture.enrollment.refreshHosts()
        await fixture.enrollment.tick()
        for member in [first, next] {
            let state = await member.drain()
            checks.equal(state.push, "none")
        }
        checks.equal(fixture.worker.registered.count, 1)
        fixture.clock.pass(1)
        await fixture.enrollment.tick()
        let accepted = await fixture.enrollment.nonceArrived("retry")
        checks.isTrue(accepted)
        checks.equal(fixture.worker.registered.count, 2)
        for member in [first, next] {
            await member.registered(1, &checks)
            await member.phone.host.stop()
        }
        try checks.done()
    }

    @MainActor
    func testJoinAtExpiryWhileRenewingThenRotationAndStaleCallbacks() async throws {
        var checks = Checks()
        let fixture = Fixture()
        let original = try await Member.paired()
        let late = try await Member.paired()
        let push = fixture.enrollment
        checks.isTrue(fixture.hosts.update(original.front, scope: original.scope))
        fixture.worker.registerAnswers = [.accepted, .accepted, .accepted]
        fixture.worker.confirmAnswers = [fixture.answer("brief", lifetime: 30),
                                         fixture.answer("obsolete"), fixture.answer("replacement")]
        await push.tokenArrived(Self.first, order: 1)
        await push.nonceArrived("initial")
        await original.registered(1, &checks)
        await push.tick()
        fixture.worker.holdConfirm = true
        let renewal = Task { await push.nonceArrived("renew") }
        await checks.eventually("held renewal") { fixture.worker.confirmed.count == 2 }
        fixture.clock.pass(30)
        checks.isTrue(fixture.hosts.update(late.front, scope: late.scope))
        await push.refreshHosts()
        let withdrawn = await original.drain()
        let empty = await late.drain()
        checks.equal(withdrawn.push, "none")
        checks.equal(empty.push, "none")
        checks.isNil(empty.counted["pushAsked"])
        await push.tokenArrived(Self.second, order: 3)
        await push.tokenArrived(Self.first, order: 2)
        fixture.worker.release()
        let obsolete = await renewal.value
        checks.isFalse(obsolete)
        let staleNonce = await push.nonceArrived("old", tokenOrder: 1)
        checks.isFalse(staleNonce)
        let renewed = await push.nonceArrived("replacement", tokenOrder: 3)
        checks.isTrue(renewed)
        await push.tokenArrived(Self.first, order: 3)
        await push.refreshHosts()
        await original.registered(2, &checks)
        await late.registered(1, &checks)
        checks.equal(fixture.worker.registered.count, 3)
        for member in [original, late] {
            checks.isTrue(member.phone.world.pushRegistrations.last?.capability == "replacement")
            checks.isTrue(member.phone.world.pushRegistrations.last?.token == String(repeating: "02", count: 32))
            await member.phone.host.stop()
        }
        try checks.done()
    }

    @MainActor
    func testStoredAddressOnOfflineLaunchIsNotRevivedByRotationBack() async throws {
        var checks = Checks()
        let fixture = Fixture()
        let push = fixture.enrollment
        fixture.store.record = PushEnrollmentRecord(
            service: Self.service.address.absoluteString, environment: "sandbox",
            token: String(repeating: "01", count: 32), capability: "stored",
            expires: fixture.clock.now.addingTimeInterval(60 * 86_400))
        await push.tokenArrived(Self.first, order: 1)
        let member = try await Member.paired(legacy: true)
        checks.isTrue(fixture.hosts.update(member.front, scope: member.scope))
        await push.refreshHosts()
        await member.registered(1, &checks)
        checks.isTrue(member.phone.world.pushRegistrations.first?.capability == "stored")
        checks.equal(fixture.worker.registered.count, 0)
        fixture.worker.registerAnswers = [.unavailable, .unavailable]
        await push.tokenArrived(Self.second, order: 2)
        await push.tokenArrived(Self.first, order: 3)
        let late = try await Member.paired()
        checks.isTrue(fixture.hosts.update(late.front, scope: late.scope))
        await push.refreshHosts()
        let withdrawn = await member.drain()
        let joining = await late.drain()
        checks.equal(withdrawn.push, "none")
        checks.equal(joining.push, "none")
        checks.isNil(joining.counted["pushAsked"])
        checks.equal(fixture.worker.registered.count, 2)
        await member.phone.host.stop()
        await late.phone.host.stop()
        try checks.done()
    }

    /// Hold a front's queue without blocking a thread or relying on a delay.
    private actor Gate {
        private var open = false
        private var waiting: CheckedContinuation<Void, Never>?
        func wait() async {
            if !open { await withCheckedContinuation { waiting = $0 } }
        }
        func release() {
            open = true
            waiting?.resume()
            waiting = nil
        }
    }

    @MainActor
    func testLateJoinDoesNotRetryARefusedRegistrationOrReplaceItsFront() async throws {
        var checks = Checks()
        let fixture = Fixture()
        let older = try await Member.paired(legacy: true)
        older.phone.world.setPushAnswer(ok: false, code: "unsupported")
        checks.isTrue(fixture.hosts.update(older.front, scope: older.scope))
        try await fixture.enroll()
        await checks.eventually("older peer refused") {
            await older.phone.snapshot.push == "refused:unsupported"
        }
        let alias = ChatFront(hop: { _ in }) { _ in older.phone.host }
        checks.isFalse(fixture.hosts.update(alias, scope: nil))
        let later = try await Member.paired()
        checks.isTrue(fixture.hosts.update(later.front, scope: later.scope))
        await fixture.enrollment.refreshHosts()
        await later.registered(1, &checks)
        let state = await older.drain()
        checks.equal(state.push, "refused:unsupported")
        checks.equal(state.counted["pushAsked"], 1)
        checks.equal(fixture.worker.registered.count, 1)
        await older.phone.host.stop()
        await later.phone.host.stop()
        try checks.done()
    }

    @MainActor
    func testRemovedAndWrongPairingsCannotReceiveQueuedReplay() async throws {
        var checks = Checks()
        let fixture = Fixture()
        try await fixture.enroll()
        let removed = try await Member.paired()
        let remaining = try await Member.paired()
        let gate = Gate()
        removed.front.onHost { _ in await gate.wait() }
        checks.isTrue(fixture.hosts.update(removed.front, scope: removed.scope))
        checks.isTrue(fixture.hosts.update(remaining.front, scope: remaining.scope))
        await fixture.enrollment.refreshHosts()
        checks.isFalse(fixture.hosts.update(removed.front, scope: nil))
        await gate.release()
        await remaining.registered(1, &checks)
        checks.isTrue(fixture.hosts.update(removed.front, scope: remaining.scope))
        await fixture.enrollment.refreshHosts()
        let foreign = await removed.drain()
        checks.isNil(foreign.counted["pushAsked"])
        var wrong = removed.scope
        wrong.wipe += 1
        checks.isTrue(fixture.hosts.update(removed.front, scope: wrong))
        await fixture.enrollment.refreshHosts()
        let stale = await removed.drain()
        checks.isNil(stale.counted["pushAsked"])
        checks.equal(stale.push, "none")
        checks.isTrue(fixture.hosts.update(removed.front, scope: removed.scope))
        await fixture.enrollment.refreshHosts()
        await removed.registered(1, &checks)
        checks.isFalse(fixture.hosts.update(removed.front, scope: nil))
        let cleared = await removed.drain()
        checks.equal(cleared.push, "none")
        fixture.worker.registerAnswers = [.accepted]
        fixture.worker.confirmAnswers = [fixture.answer("new")]
        await fixture.enrollment.tokenArrived(Self.second, order: 2)
        await fixture.enrollment.nonceArrived("next")
        await fixture.enrollment.refreshHosts()
        await remaining.registered(2, &checks)
        let final = await removed.drain()
        checks.equal(final.push, "none")
        checks.equal(final.counted["pushAsked"], 1)
        await removed.phone.host.stop()
        await remaining.phone.host.stop()
        try checks.done()
    }

    @MainActor
    func testRevocationCancelsQueuedOfferAndLateJoinCannotResurrectIt() async throws {
        var checks = Checks()
        let fixture = Fixture()
        let member = try await Member.paired()
        let late = try await Member.paired()
        let gate = Gate()
        member.front.onHost { _ in await gate.wait() }
        checks.isTrue(fixture.hosts.update(member.front, scope: member.scope))
        try await fixture.enroll()
        fixture.clock.pass(55 * 86_400)
        fixture.worker.registerAnswers = [.tokenGone]
        await fixture.enrollment.tick()
        checks.isTrue(fixture.hosts.update(late.front, scope: late.scope))
        await fixture.enrollment.refreshHosts()
        await fixture.enrollment.tokenArrived(Self.first, order: 1)
        await gate.release()
        let phase = await fixture.enrollment.phase
        checks.equal(phase, .awaitingAppleToken)
        checks.equal(fixture.worker.registered.count, 2)
        for host in [member, late] {
            let state = await host.drain()
            checks.equal(state.push, "none")
            checks.isNil(state.counted["pushAsked"])
            await host.phone.host.stop()
        }
        try checks.done()
    }

    @MainActor
    func testDisabledAndStandaloneDoNotSubscribeOtherHosts() async throws {
        var checks = Checks()
        checks.isNil(PushService.from(info: nil))
        checks.isNil(PushService.from(info: [PushService.addressKey: "", PushService.environmentKey: "sandbox"]))
        let fixture = Fixture()
        let only = try await Member.paired(legacy: true)
        let unrelated = try await Member.paired()
        checks.isTrue(fixture.hosts.update(unrelated.front, scope: unrelated.scope))
        fixture.worker.registerAnswers = [.accepted]
        fixture.worker.confirmAnswers = [fixture.answer("solo")]
        let clock = fixture.clock
        let push = PushEnrollment(service: Self.service, worker: fixture.worker, store: fixture.store,
                                  now: { clock.now }, sink: .toHost(of: only.front))
        await push.tokenArrived(Self.first)
        await push.nonceArrived("solo")
        await push.refreshHosts()
        await only.registered(1, &checks)
        let untouched = await unrelated.drain()
        checks.equal(untouched.push, "none")
        checks.equal(fixture.worker.registered.count, 1)
        await only.phone.host.stop()
        await unrelated.phone.host.stop()
        try checks.done()
    }
}

/// The test never sends chat, deletes a row or starts an update. All
/// incoming rows belong to one synthetic peer and stay in memory.
private final class PushChat: ChatStore, UpdateRequestStore {
    private var entries: [ChatRow] = []
    var updateRequests: any UpdateRequestStore { self }
    func rows(of assistant: String) -> Stored<[ChatRow]> { .value(entries.filter { $0.scope.assistant == assistant }) }
    func add(_ row: ChatRow) throws {
        if !entries.contains(where: { $0.localID == row.localID }) { entries.append(row) }
    }
    func purges() -> Stored<[Purge]> { .value([]) }
    func known() -> Stored<[KnownChat]> { .value([]) }
    func owed() -> Stored<[String]> { .value([]) }
    func owePurge(assistant: String, before wipe: Int64) throws {}
    func releasePurge(assistant: String, before wipe: Int64) throws {}
    func reconcileUpdates(_ file: LinkFileProbe.Contents, scope: ChatScope, adding id: String?) throws {}
    func recordUpdateReply(_ id: String, number: Int64, scope: ChatScope) throws -> Bool { false }
    func isUpdate(_ id: String, scope: ChatScope) throws -> Bool { false }
    func removeUpdatesAfterUnpairing(device: String) throws {}
    func setState(_ state: ChatRow.State, code: String?, itemID: String, scope: ChatScope) throws { throw TestFailure.injected }
    func resubmit(localID: String, itemID: String, scope: ChatScope) throws { throw TestFailure.injected }
    func setIncomingCode(_ code: String?, localID: String, scope: ChatScope) throws { throw TestFailure.injected }
    func erase(assistant: String) throws { throw TestFailure.injected }
    func erase(assistant: String, before wipe: Int64) throws { entries.removeAll { $0.scope.wipe < wipe } }
    func eraseChat(continuing scope: ChatScope, file: LinkFileProbe.Contents) throws { throw TestFailure.injected }
    func endPairing(_ scope: ChatScope, name: String, held: Set<String>, at: Int64) throws { throw TestFailure.injected }
    func carry(localID: String, as row: ChatRow) throws { throw TestFailure.injected }
    func owe(assistant: String) throws { throw TestFailure.injected }
    func release(assistant: String) throws { throw TestFailure.injected }
}
