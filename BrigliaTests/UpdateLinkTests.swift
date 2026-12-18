import BrigliaLink
import SQLite3
import XCTest

final class UpdateLinkTests: XCTestCase {
    private let token = "abcdef0123456789"
    private let admission = "0123456789abcdef0123456789abcdef"
    private let expectedCaps = LinkJSON.array([.string("updates_ui")])
    private let ordinarySections = LinkJSON.array(RemoteState.sections.map { .string($0) })
    private var status: LinkJSON {
        .object([.init("updates", .object([
            .init("schema", .integer(1)), .init("assistant", .string("default")),
            .init("token", .string(token)), .init("upgrade_token", .string(admission)), .init("generation", .integer(0)),
            .init("cli", .object([.init("version", .string("0.2.84")), .init("latest", .null),
                                  .init("check", .string("ok")), .init("checked_at", .integer(12))])),
            .init("app", .object([.init("kind", .string("none")), .init("version", .null), .init("offer", .null),
                                  .init("check", .string("none")), .init("checked_at", .null)])),
            .init("active", .null), .init("can_update", .bool(true)), .init("can_cancel", .bool(false))
        ]))])
    }

    func testCapabilityNeedsProofInThisChatAndFallsBackOnCurrentSchema() throws {
        let first = ChatScope(assistant: "a", device: "b", wipe: 0)
        var desk = RemoteDesk()
        desk.turn(to: first)
        var attempts: [LinkJSON?] = []
        func read(_ id: String) throws -> ControlMessage {
            attempts = []
            return try desk.stateGet(id: id) { fields in
                attempts.append(fields.first { $0.name == "caps" }?.value)
                // Reproduce C1a's closed schema even when the linked encoder accepts caps.
                if fields.contains(where: { $0.name == "caps" }) { throw ControlFailure.unexpectedField }
                return try ControlMessage(.stateGet, fields)
            }
        }
        let original = try read("one")
        XCTAssertEqual(attempts, [nil])
        let answer = try ControlMessage(.state, [
            .init("id", .string("one")), .init("v", .integer(1)),
            .init("sections", .object([.init("status", status)]))
        ])
        XCTAssertFalse(desk.took(state: answer, now: 0))
        _ = try read("two")
        XCTAssertEqual(attempts, [nil])
        desk.asking("one", now: 1)
        XCTAssertTrue(desk.took(state: answer, now: 2))
        let fallback = try read("one")
        XCTAssertEqual(attempts, [.array([.string(RemoteDesk.updatesCapability)]), nil])
        XCTAssertEqual(original, fallback)
        XCTAssertNil(fallback.value("caps"))
        desk.turn(to: ChatScope(assistant: "a", device: "b", wipe: 1))
        _ = try read("three")
        XCTAssertEqual(attempts, [nil])
        desk.turn(to: first)
        _ = try read("four")
        XCTAssertEqual(attempts.count, 2)
    }

    func testDefaultBuilderNeedsValidSchemaOneProofForThisChat() throws {
        let first = ChatScope(assistant: "a", device: "b", wipe: 0)
        var desk = RemoteDesk()
        desk.turn(to: first)
        func answer(_ id: String, _ status: LinkJSON) throws -> ControlMessage {
            try ControlMessage(.state, [
                .init("id", .string(id)), .init("v", .integer(1)),
                .init("sections", .object([.init("status", status)]))
            ])
        }
        let initial = try desk.stateGet(id: "first")
        XCTAssertEqual(initial.value("sections"), ordinarySections)
        XCTAssertNil(initial.value("caps"))
        desk.asking("first", now: 0)
        XCTAssertFalse(try desk.took(state: answer("wrong", status), now: 1))
        XCTAssertNil(try desk.stateGet(id: "pending").value("caps"))

        // Change just the schema on an otherwise valid block.
        let fields = try XCTUnwrap(status.member("updates")?.members)
        let future = fields.map { $0.name == "schema" ? LinkJSON.Member("schema", .integer(2)) : $0 }
        let unknown = LinkJSON.object([.init("updates", .object(future))])
        XCTAssertTrue(try desk.took(state: answer("first", unknown), now: 2))
        XCTAssertNil(try desk.stateGet(id: "second").value("caps"))
        desk.asking("second", now: 3)
        let incomplete = LinkJSON.object([.init("updates", .object([.init("schema", .integer(1))]))])
        XCTAssertTrue(try desk.took(state: answer("second", incomplete), now: 4))
        XCTAssertNil(try desk.stateGet(id: "third").value("caps"))
        desk.asking("third", now: 5)
        XCTAssertTrue(try desk.took(state: answer("third", status), now: 6))
        let proved = try desk.stateGet(id: "proved")
        XCTAssertEqual(proved.value("sections"), ordinarySections)
        XCTAssertEqual(proved.value("caps"), expectedCaps)

        for other in [ChatScope(assistant: "other", device: "b", wipe: 0),
                      ChatScope(assistant: "a", device: "other", wipe: 0),
                      ChatScope(assistant: "a", device: "b", wipe: 1)] {
            desk.asking("proved", now: 7)
            desk.turn(to: other)
            XCTAssertNil(try desk.stateGet(id: "beforeLateAnswer").value("caps"))
            XCTAssertFalse(try desk.took(state: answer("proved", status), now: 8))
            XCTAssertNil(try desk.stateGet(id: "other").value("caps"))
            desk.turn(to: first)
            XCTAssertEqual(try desk.stateGet(id: "proved").value("caps"), expectedCaps)
        }
    }

    func testHostsOnlyReadOmitsCapsAfterProof() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        world.act { _, peer, _ in peer.stateSections["status"] = self.status }
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("updates proof") { await phone.snapshot.remote.state?.status?.updates != nil }
        let initial = await phone.snapshot
        XCTAssertTrue(initial.remote.hasSeenUpdates)
        let before = world.act { _, peer, _ in peer.requests.count }
        await phone.host.hostPicker(open: true, scope: initial.scope)
        await until("hosts listing answered") { await phone.snapshot.remote.hostPicker.listing != nil }
        let listings = world.act { _, peer, _ in peer.requests.dropFirst(before).filter { $0.type == .stateGet } }
        XCTAssertEqual(listings.count, 1)
        XCTAssertEqual(listings.first?.value("sections"), .array([.string("hosts")]))
        XCTAssertEqual(listings.first?.text("provider"), "openrouter")
        XCTAssertTrue(listings.allSatisfy { $0.value("caps") == nil })
        await phone.host.stop()
    }

    func testLegacyPeerNeverReceivesCapsOnOrdinaryRefreshes() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        func requests(_ type: ControlType) -> [ControlMessage] {
            world.act { _, peer, _ in peer.requests.filter { $0.type == type } }
        }
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("legacy status") { await phone.snapshot.remote.state?.status != nil }
        let initial = await phone.snapshot
        XCTAssertNil(initial.remote.state?.status?.updates)
        XCTAssertEqual(requests(.stateGet).count, 1)
        for _ in 0..<2 {
            let count = requests(.stateGet).count
            await phone.host.refreshState(scope: initial.scope)
            await phone.pass(seconds: 2)
            await until("legacy refresh answered") {
                let reads = requests(.stateGet)
                guard reads.count > count, let id = reads.last?.requestID else { return false }
                return await phone.snapshot.remote.state?.id == id
            }
        }
        XCTAssertTrue(requests(.stateGet).allSatisfy { $0.value("sections") == ordinarySections })
        XCTAssertTrue(requests(.stateGet).allSatisfy { $0.value("caps") == nil })
        await phone.host.stop()
    }

    func testOldComputerNeverGetsNewCommands() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("old status") { await phone.snapshot.remote.state?.status != nil }
        let scope = await phone.snapshot.scope
        let commands: [PhoneCommand] = [.upgradeAll(token: token, admission: admission), .upgradeCheck, .upgradeCancelID(admission)]
        for command in commands {
            let asked = await phone.host.ask(.command(command), tag: UUID(), scope: scope)
            XCTAssertFalse(asked)
        }
        let snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.remote.records.isEmpty)
        XCTAssertFalse(world.act { _, peer, _ in peer.requests.contains { $0.type == .command } })
        await phone.host.stop()
    }

    func testAdmissionIDValidationNoChatAndRefreshAfterEachResult() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        world.act { _, peer, _ in
            peer.stateSections["status"] = self.status
            peer.resultFor = { _ in (true, "done", ["control-only update result"]) }
        }
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("first updates block") { await phone.snapshot.remote.state?.status?.updates != nil }
        let scope = await phone.snapshot.scope
        func requests(_ type: ControlType) -> [ControlMessage] {
            world.act { _, peer, _ in peer.requests.filter { $0.type == type } }
        }
        func ask(_ command: PhoneCommand) async -> Bool {
            await phone.host.ask(.command(command), tag: UUID(), scope: scope)
        }
        // The manual clock has not advanced. This first read supplied the proof.
        let unproved = requests(.stateGet)
        XCTAssertEqual(unproved.count, 1)
        let initial = try XCTUnwrap(unproved.first)
        let proof = await phone.snapshot.remote.state
        XCTAssertEqual(initial.requestID, proof?.id)
        XCTAssertEqual(initial.value("sections"), ordinarySections)
        XCTAssertTrue(unproved.allSatisfy { $0.value("caps") == nil })
        let invalid: [PhoneCommand] = [
            .upgradeAll(token: token.uppercased(), admission: admission),
            .upgradeAll(token: token, admission: admission.uppercased()),
            .upgradeAll(token: String(token.dropLast()), admission: admission),
            .upgradeAll(token: token, admission: admission + "0"),
            .upgradeCancelID(admission + "\n"), .upgradeCancelID("g" + String(admission.dropFirst()))
        ]
        for command in invalid {
            XCTAssertNil(command.line)
            let accepted = await ask(command)
            XCTAssertFalse(accepted)
        }
        let before = await phone.snapshot.remote
        XCTAssertTrue(before.records.isEmpty)
        XCTAssertTrue(requests(.command).isEmpty)
        let update = PhoneCommand.upgradeAll(token: token, admission: admission)
        XCTAssertTrue(update.interrupts)
        let commands: [PhoneCommand] = [update, .upgradeCancelID(admission), .upgradeCheck, .upgradeCheck]
        for (index, command) in commands.enumerated() {
            let count = requests(.stateGet).count
            let asked = await ask(command)
            XCTAssertTrue(asked)
            if index == 0 {
                let repeated = await ask(update)
                XCTAssertFalse(repeated)
            }
            await until("numbered control answer") {
                let records = await phone.snapshot.remote.records
                return records.count == index + 1 && records.last?.phase == .done(ok: true, code: "done", lines: ["control-only update result"])
            }
            // Only advance past the read spacing once this command has answered.
            XCTAssertEqual(requests(.stateGet).count, count)
            await phone.pass(seconds: 2)
            await until("ordinary state read after answer") { requests(.stateGet).count > count }
            let refresh = try XCTUnwrap(requests(.stateGet).dropFirst(count).first)
            XCTAssertEqual(refresh.value("sections"), ordinarySections)
            XCTAssertEqual(refresh.value("caps"), expectedCaps)
            let id = try XCTUnwrap(refresh.requestID)
            await until("this refresh answered") { await phone.snapshot.remote.state?.id == id }
        }
        let received = requests(.command)
        XCTAssertEqual(received.compactMap { $0.text("line") },
                       ["/upgrade all \(token)", "/upgrade cancel \(admission)", "/upgrade check", "/upgrade check"])
        XCTAssertEqual(received.first?.requestID, admission)
        XCTAssertEqual(Set(received.compactMap(\.requestID)).count, 4)
        XCTAssertTrue(received.dropFirst().allSatisfy { $0.requestID?.count == 16 })
        // C2 accepts caps. Every ordinary read after the proof must carry exactly this array.
        let refreshes = requests(.stateGet).dropFirst(unproved.count)
        XCTAssertGreaterThanOrEqual(refreshes.count, commands.count)
        XCTAssertTrue(refreshes.allSatisfy { $0.value("sections") == ordinarySections && $0.value("caps") == expectedCaps })
        let rows = await phone.rows
        XCTAssertFalse(rows.contains { $0.text.contains("control-only update result") || $0.text.contains("/upgrade") })
        await phone.host.stop()
    }

    func testUpdateResultsAfterRestartHaveNoRowOrBody() async throws {
        for command in [PhoneCommand.upgradeCheck, .upgradeAll(token: token, admission: admission), .upgradeCancelID(admission)] {
            try await checkUpdateReply(command, unified: true, restart: true)
        }
    }

    func testNotificationSwitchRepliesStayOutOfChatAcrossRestartAndSQLiteReopen() async throws {
        for enabled in [true, false] {
            let command = PhoneCommand.updateCheck(enabled)
            XCTAssertFalse(command.upgradeFamily, "Settings owns this press")
            XCTAssertEqual(command.line, enabled ? "/upgradecheck on" : "/upgradecheck off")
            try await checkUpdateReply(command, unified: true, restart: true)
        }
    }

    func testNotificationSwitchStillReceivesItsSettingsPressNote() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        let lines = ["Update checks are off.", "Use /upgrade to update."]
        world.act { _, peer, _ in peer.resultFor = { _ in (true, "done", lines) } }
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status") { await phone.snapshot.remote.state?.status != nil }
        let scope = await phone.snapshot.scope
        let tag = UUID()
        let asked = await phone.host.ask(.command(.updateCheck(false)), tag: tag, scope: scope)
        XCTAssertTrue(asked)
        await until("the switch has its own reply") {
            let press = await phone.snapshot.remote.records.first { $0.tag == tag }
            return press?.ask == .command(.updateCheck(false)) && press?.phase == .done(ok: true, code: "done", lines: lines)
        }
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        await phone.host.stop()
    }

    func testOrdinaryStopReplyIsStoredUnchangedAcrossRestartAndSQLiteReopen() async throws {
        try await checkStopReply(["Stopped all work."])
        // A computer that still includes the cancellation line gets no
        // phone-side prose filtering either.
        try await checkStopReply(["Stopped all work.", "The waiting update was cancelled."])
    }

    private func checkStopReply(_ lines: [String]) async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status") { await phone.snapshot.remote.state?.status != nil }
        let initial = await phone.snapshot
        let scope = try XCTUnwrap(initial.scope)
        world.act { _, peer, _ in
            peer.answerRequests = false
            peer.resultFor = { _ in (true, "done", lines) }
        }
        let asked = await phone.host.ask(.stop, tag: UUID(), scope: scope)
        XCTAssertTrue(asked)
        func stopID() -> String? {
            world.act { _, peer, _ in peer.requests.first { $0.type == .stop }?.requestID }
        }
        await until("Stop held") { stopID() != nil }
        let id = try XCTUnwrap(stopID())
        world.act { _, peer, _ in peer.answerRequests = true }
        await phone.restart()
        await until("reconnected") {
            await phone.pass(seconds: 6)
            return await phone.snapshot.reconciled
        }
        let before = try XCTUnwrap(world.device?.counter)
        world.act { _, peer, now in peer.answerHeldRequests(now: now) }
        await until("Stop acknowledged") {
            await phone.pass(seconds: 2)
            return (world.device?.acknowledged ?? 0) > before
        }
        await phone.host.stop()
        let reopened = SQLiteChatStore(url: phone.directory.appendingPathComponent("chat.sqlite"))
        XCTAssertFalse(try reopened.isUpdate(id, scope: scope))
        let expected = try ControlMessage(.result, [
            .init("id", .string(id)), .init("ok", .bool(true)), .init("code", .string("done")),
            .init("lines", .array(lines.map { .string($0) }))
        ])
        guard case .value(let rows) = reopened.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.kind, .control)
        XCTAssertEqual(rows.first?.text, expected.encoded())
    }

    func testLegacyUpgradeResultsHaveNoRowOrBody() async throws {
        for command in [PhoneCommand.upgrade, .upgradeStatus, .upgradeCancel] {
            try await checkUpdateReply(command, unified: false, restart: false)
        }
        try await checkUpdateReply(.upgrade, unified: false, restart: true)
    }

    func testRetentionProtectsOutstandingRequestsAndUnacknowledgedReplies() throws {
        let clock = ManualClock()
        let phone = TestPhone(world: TestWorld(clock: clock))
        let url = phone.directory.appendingPathComponent("retention.sqlite")
        var store = SQLiteChatStore(url: url, clock: clock)
        let scope = ChatScope(assistant: "bree", device: "phone", wipe: 0)
        var file = LinkFileProbe.Contents(assistant: scope.assistant, paired: true, nextNumber: 1)
        // 1 has left the request stream but its result hasn't arrived.
        // 2 has a durable result but is still in the outgoing file.
        for n in Int64(1)...258 {
            try store.reconcileUpdates(file, scope: scope, adding: String(n))
            file.nextNumber = n + 1
            if n == 2 { file.items.append((n, String(n))) }
            if n > 1 {
                XCTAssertTrue(try store.recordUpdateReply(String(n), number: n, scope: scope))
                if n < 258 { file.have = n }
            }
        }
        try store.reconcileUpdates(file, scope: scope, adding: nil)
        store = SQLiteChatStore(url: url, clock: clock)
        for n in 1...258 {
            XCTAssertEqual(try store.isUpdate(String(n), scope: scope), n != 3 && n != 4, "request \(n)")
        }
        clock.advance(seconds: 14 * 86_400 + 1)
        store = SQLiteChatStore(url: url, clock: clock)
        try store.reconcileUpdates(file, scope: scope, adding: nil)
        XCTAssertFalse(try store.isUpdate("257", scope: scope))
        for id in ["1", "2", "258"] { XCTAssertTrue(try store.isUpdate(id, scope: scope)) }
        // The last result was received, but a cumulative save stopped at 257.
        file.have = 258
        file.items.removeAll()
        try store.reconcileUpdates(file, scope: scope, adding: nil)
        XCTAssertFalse(try store.isUpdate("258", scope: scope))
        XCTAssertFalse(try store.isUpdate("2", scope: scope))
        XCTAssertTrue(try store.isUpdate("1", scope: scope))
    }

    func testAllProtectedRefusesAnotherReservationUntilOneSettles() throws {
        let clock = ManualClock()
        let phone = TestPhone(world: TestWorld(clock: clock))
        let store = SQLiteChatStore(url: phone.directory.appendingPathComponent("full.sqlite"), clock: clock)
        let scope = ChatScope(assistant: "a", device: "phone", wipe: 0)
        var file = LinkFileProbe.Contents(assistant: scope.assistant, paired: true, nextNumber: 257)
        for n in Int64(1)...256 {
            file.updates.append(.init(id: String(n), number: n, at: clock.current.milliseconds))
            file.items.append((n, String(n)))
        }
        try store.reconcileUpdates(file, scope: scope, adding: nil)
        XCTAssertThrowsError(try store.reconcileUpdates(file, scope: scope, adding: "new"))
        XCTAssertFalse(try store.isUpdate("new", scope: scope))
        XCTAssertTrue(try store.isUpdate("1", scope: scope))
        file.items.removeFirst()
        XCTAssertTrue(try store.recordUpdateReply("1", number: 1, scope: scope))
        XCTAssertThrowsError(try store.reconcileUpdates(file, scope: scope, adding: "new"))
        file.have = 1
        try store.reconcileUpdates(file, scope: scope, adding: "new")
        XCTAssertFalse(try store.isUpdate("1", scope: scope))
        XCTAssertTrue(try store.isUpdate("new", scope: scope))
        // A crash before enqueue leaves next unchanged.
        try store.reconcileUpdates(file, scope: scope, adding: nil)
        XCTAssertFalse(try store.isUpdate("new", scope: scope))
    }

    func testEraseRemovesUpdateMarkersEvenWhenThereAreNoChatRows() throws {
        let phone = TestPhone(world: TestWorld(clock: ManualClock()))
        let url = phone.directory.appendingPathComponent("erase.sqlite")
        let store = SQLiteChatStore(url: url)
        let old = ChatScope(assistant: "a", device: "phone", wipe: 0)
        let new = ChatScope(assistant: "a", device: "phone", wipe: 1)
        let other = ChatScope(assistant: "b", device: "phone", wipe: 0)
        for scope in [old, new, other] {
            let file = LinkFileProbe.Contents(assistant: scope.assistant, paired: true, generation: scope.wipe, nextNumber: 1)
            try store.reconcileUpdates(file, scope: scope, adding: "same")
            XCTAssertTrue(try store.isUpdate("same", scope: scope))
        }
        try store.owePurge(assistant: "a", before: 1)
        guard case .value(let purges) = store.purges() else { return XCTFail("unreadable purges") }
        XCTAssertEqual(purges, [Purge(assistant: "a", before: 1)])
        try store.erase(assistant: "a", before: 1)
        XCTAssertFalse(try store.isUpdate("same", scope: old))
        XCTAssertTrue(try store.isUpdate("same", scope: new))
        try store.erase(assistant: "a")
        let reopened = SQLiteChatStore(url: url)
        XCTAssertFalse(try reopened.isUpdate("same", scope: new))
        XCTAssertTrue(try reopened.isUpdate("same", scope: other))
    }

    func testLocalDeleteRetriesAcrossRestartAndOnlyStoresTheDelayedOrdinaryReply() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status") { await phone.snapshot.remote.state?.status != nil }
        let initial = await phone.snapshot
        let scope = try XCTUnwrap(initial.scope)
        let url = phone.directory.appendingPathComponent("chat.sqlite")
        try world.act { _, peer, now in try peer.post("before local deletion", now: now) }
        await until("old chat stored and acknowledged") {
            let rows = await phone.rows
            return rows.map(\.text) == ["before local deletion"] && world.device?.acknowledged == world.device?.counter
        }
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await phone.snapshot.relaysUp == 0 }
        let commands: [PhoneCommand] = [.updateCheck(false), .upgradeStatus, .exportMind(lite: false)]
        var ids: [String] = []
        for command in commands {
            let sent = await phone.host.ask(.command(command), tag: UUID(), scope: scope)
            XCTAssertTrue(sent)
            let records = await phone.snapshot.remote.records
            ids.append(try XCTUnwrap(records.last?.id))
        }
        let exportID = try XCTUnwrap(ids.last)
        let file = try XCTUnwrap(LinkFileProbe.read(phone.disk.load(.app)))
        XCTAssertEqual(file.items.map(\.itemID), ids)

        // SQLite committed, but the erase reported failure before the
        // durable duty could be released. The next host cannot read the link file.
        phone.chat.failNextErases(1, afterWriting: true)
        try await phone.host.deleteChat(assistant: scope.assistant)
        guard case .value(let deleted) = phone.chat.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertTrue(deleted.isEmpty)
        phone.disk.setUnreadable(true)
        await phone.restart()
        await phone.pass(seconds: 6)
        let paused = await phone.snapshot
        XCTAssertTrue(paused.indeterminate)
        guard case .value(let owed) = phone.chat.owed() else { return XCTFail("unreadable duties") }
        XCTAssertEqual(owed, [scope.assistant])
        for id in ids.dropLast() { XCTAssertTrue(try phone.chat.updateRequests.isUpdate(id, scope: scope)) }
        phone.disk.setUnreadable(false)
        await until("retried deletion complete while offline") {
            await phone.pass(seconds: 6)
            return await phone.snapshot.chatLoaded
        }
        guard case .value(let left) = phone.chat.owed() else { return XCTFail("unreadable duties") }
        XCTAssertTrue(left.isEmpty)
        let reopened = SQLiteChatStore(url: url)
        for id in ids.dropLast() { XCTAssertTrue(try reopened.isUpdate(id, scope: scope)) }
        XCTAssertFalse(try reopened.isUpdate(exportID, scope: scope))
        let ordinary = ["Export ready.", "Includes /upgrade instructions."]
        let update = "Automatic update checks are off."
        world.act { _, peer, _ in
            peer.resultFor = { message in
                if message.requestID == exportID { return (true, "done", ordinary) }
                return (true, "done", message.text("line") == "/upgradecheck off" ? [update] : [])
            }
        }
        let before = try XCTUnwrap(world.device?.counter)
        world.setOffline(false)
        await until("all three numbered replies acknowledged") {
            await phone.pass(seconds: 2)
            let snapshot = await phone.snapshot
            return snapshot.unanswered == 0 && world.device?.acknowledged == before + Int64(commands.count)
        }
        await phone.host.stop()
        for id in ids.dropLast() { XCTAssertFalse(try reopened.isUpdate(id, scope: scope)) }
        let expected = try ControlMessage(.result, [
            .init("id", .string(exportID)), .init("ok", .bool(true)), .init("code", .string("done")),
            .init("lines", .array(ordinary.map { .string($0) }))
        ])
        guard case .value(let rows) = reopened.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertEqual(rows.map(\.kind), [.control])
        XCTAssertEqual(rows.map(\.text), [expected.encoded()])
        XCTAssertFalse(rows.contains { $0.text.contains(update) || $0.text.contains("before local deletion") })
    }

    func testLocalDeleteAfterOutgoingReceiptProtectsMissingAndReplayableReply() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status") { await phone.snapshot.remote.state?.status != nil }
        let initial = await phone.snapshot
        let scope = try XCTUnwrap(initial.scope)
        let lines = ["A delayed upgrade result"]
        world.act { _, peer, _ in
            peer.answerRequests = false
            peer.resultFor = { _ in (true, "done", lines) }
        }
        let sent = await phone.host.ask(.command(.upgrade), tag: UUID(), scope: scope)
        XCTAssertTrue(sent)
        await until("command held") { world.act { _, peer, _ in peer.requests.contains { $0.type == .command } } }
        let id = try XCTUnwrap(world.act { _, peer, _ in peer.requests.first { $0.type == .command }?.requestID })
        // finishEffect publishes the numbered result before the outgoing
        // receipt. Lose just that result, letting the request leave the file.
        world.act { room, peer, now in
            peer.answerRequests = true
            room.relay.faults.loseNext = 1
            peer.answerHeldRequests(now: now)
        }
        await until("receipt without the result") {
            let state = await phone.snapshot
            return state.unanswered == 0 && state.remote.records.last?.phase == .done(ok: true, code: "done", lines: nil)
        }
        let file = try XCTUnwrap(LinkFileProbe.read(phone.disk.load(.app)))
        XCTAssertTrue(file.items.isEmpty)
        XCTAssertEqual(file.have, initial.storedThrough)
        XCTAssertEqual(world.device?.counter, file.have + 1)
        try await phone.host.deleteChat(assistant: scope.assistant)
        XCTAssertTrue(try phone.chat.updateRequests.isUpdate(id, scope: scope))

        phone.disk.failSaves { _, bytes in (LinkFileProbe.read(bytes)?.have ?? 0) > file.have }
        await phone.pass(seconds: Double(AssistantLink.resendSeconds))
        await until("numbered result arrived despite failed cumulative save") {
            await phone.snapshot.remote.records.last?.phase == .done(ok: true, code: "done", lines: lines)
        }
        let beforeReplay = try XCTUnwrap(LinkFileProbe.read(phone.disk.load(.app)))
        XCTAssertEqual(beforeReplay.have, file.have)
        XCTAssertTrue(beforeReplay.items.isEmpty)
        guard case .value(let first) = phone.chat.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertTrue(first.isEmpty)
        try await phone.host.deleteChat(assistant: scope.assistant)
        await phone.host.stop()
        let store = SQLiteChatStore(url: phone.directory.appendingPathComponent("chat.sqlite"))
        XCTAssertTrue(try store.isUpdate(id, scope: scope))
        phone.disk.failSaves(where: nil)
        await phone.restart()
        await until("replayed result durably acknowledged") {
            await phone.pass(seconds: 2)
            return world.device?.acknowledged == file.have + 1
        }
        await phone.host.stop()
        XCTAssertEqual(LinkFileProbe.read(phone.disk.load(.app))?.have, file.have + 1)
        XCTAssertFalse(try store.isUpdate(id, scope: scope))
        guard case .value(let rows) = store.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(rows.contains { $0.text.contains(lines[0]) })
    }

    func testLocalEraseSettlesBothStreamsAndOnlyRetainsProtectedLiveMarkers() throws {
        let clock = ManualClock()
        let phone = TestPhone(world: TestWorld(clock: clock))
        let url = phone.directory.appendingPathComponent("continuing.sqlite")
        let store = SQLiteChatStore(url: url, clock: clock)
        let live = ChatScope(assistant: "a", device: "phone", wipe: 2)
        let previous = ChatScope(assistant: "a", device: "other", wipe: 2)
        let wiped = ChatScope(assistant: "a", device: "phone", wipe: 1)
        let unrelated = ChatScope(assistant: "b", device: "phone", wipe: 2)
        for scope in [previous, wiped, unrelated] {
            let file = LinkFileProbe.Contents(assistant: scope.assistant, paired: true, generation: scope.wipe, nextNumber: 1)
            try store.reconcileUpdates(file, scope: scope, adding: "missing")
        }
        var file = LinkFileProbe.Contents(assistant: live.assistant, paired: true, generation: live.wipe, nextNumber: 1)
        for (index, id) in ["missing", "held", "settled", "replay", "unsent"].enumerated() {
            file.nextNumber = Int64(index + 1)
            try store.reconcileUpdates(file, scope: live, adding: id)
        }
        file.items = [(2, "held")]
        XCTAssertTrue(try store.recordUpdateReply("held", number: 1, scope: live))
        XCTAssertTrue(try store.recordUpdateReply("settled", number: 2, scope: live))
        XCTAssertTrue(try store.recordUpdateReply("replay", number: 3, scope: live))
        file.have = 2
        try store.add(ChatRow(localID: "row", scope: live, direction: .incoming, number: 1, itemID: "item",
                              role: "assistant", kind: .text, text: "to erase", sentAt: 1, state: .shown, code: nil))
        var wrong = file
        wrong.generation += 1
        XCTAssertThrowsError(try store.eraseChat(continuing: live, file: wrong))
        guard case .value(let before) = store.rows(of: live.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertEqual(before.map(\.text), ["to erase"])
        XCTAssertTrue(try store.isUpdate("settled", scope: live))
        try store.eraseChat(continuing: live, file: file)
        let reopened = SQLiteChatStore(url: url, clock: clock)
        guard case .value(let rows) = reopened.rows(of: live.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertTrue(rows.isEmpty)
        for id in ["missing", "held", "replay"] { XCTAssertTrue(try reopened.isUpdate(id, scope: live)) }
        for id in ["settled", "unsent"] { XCTAssertFalse(try reopened.isUpdate(id, scope: live)) }
        for scope in [previous, wiped] { XCTAssertFalse(try reopened.isUpdate("missing", scope: scope)) }
        XCTAssertTrue(try reopened.isUpdate("missing", scope: unrelated))
        file.items.removeAll()
        file.have = 3
        try reopened.reconcileUpdates(file, scope: live, adding: nil)
        XCTAssertFalse(try reopened.isUpdate("held", scope: live))
        XCTAssertFalse(try reopened.isUpdate("replay", scope: live))
        XCTAssertTrue(try reopened.isUpdate("missing", scope: live))
    }

    func testOnlyConfirmedForgetClearsMarkersProtectedByLocalDeletion() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status") { await phone.snapshot.remote.state?.status != nil }
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await phone.snapshot.relaysUp == 0 }
        let initial = await phone.snapshot
        let scope = try XCTUnwrap(initial.scope)
        let sent = await phone.host.ask(.command(.upgradeStatus), tag: UUID(), scope: scope)
        XCTAssertTrue(sent)
        let records = await phone.snapshot.remote.records
        let id = try XCTUnwrap(records.last?.id)
        try await phone.host.deleteChat(assistant: scope.assistant)
        phone.disk.failNextSaves(1)
        let failed = await phone.host.forget()
        XCTAssertEqual(failed, .unchanged)
        XCTAssertTrue(try phone.chat.updateRequests.isUpdate(id, scope: scope))
        let ended = await phone.host.forget()
        XCTAssertEqual(ended, .ended)
        await phone.host.stop()
        let reopened = SQLiteChatStore(url: phone.directory.appendingPathComponent("chat.sqlite"))
        XCTAssertFalse(try reopened.isUpdate(id, scope: scope))
    }

    func testImportRequiresAnIdentifiableCommandMatchingTheItem() throws {
        let command = try ControlMessage(.command, [.init("id", .string("update")), .init("line", .string("/upgrade"))])
        let other = try ControlMessage(.command, [.init("id", .string("other")), .init("line", .string("/upgrades"))])
        func item(_ number: Int64, _ id: String, _ content: String, kind: Int = LinkEnvelope.controlKind) -> LinkJSON {
            .object([.init("gen", .integer(0)), .init("seq", .integer(number)), .init("mid", .string(id)),
                     .init("kind", .integer(Int64(kind))), .init("content", .string(content)), .init("at", .integer(1))])
        }
        let document = LinkJSON.object([
            .init("v", .integer(1)), .init("erase", .array([])), .init("gen", .integer(0)),
            .init("items", .array([
                item(1, "other", other.encoded()), item(2, "missing", "{}"),
                item(3, "mismatch", command.encoded()), item(4, "update", command.encoded(), kind: DirectMessage.chatKind)
            ]))
        ])
        let file = try XCTUnwrap(LinkFileProbe.read(Array(document.encoded().utf8), includeUpdates: true))
        XCTAssertEqual(file.items.count, 4)
        XCTAssertTrue(file.updates.isEmpty)
    }

    func testBuildSixOutstandingCommandsAreImportedBeforeReconnect() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status") { await phone.snapshot.remote.state?.status != nil }
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await phone.snapshot.relaysUp == 0 }
        let initial = await phone.snapshot
        let scope = try XCTUnwrap(initial.scope)
        let commands: [PhoneCommand] = [.upgrade, .upgradeStatus, .updateCheck(true), .updateCheck(false), .exportMind(lite: false)]
        var ids: [String] = []
        for command in commands {
            let asked = await phone.host.ask(.command(command), tag: UUID(), scope: scope)
            XCTAssertTrue(asked)
            let records = await phone.snapshot.remote.records
            ids.append(try XCTUnwrap(records.last?.id))
        }
        await phone.host.stop()
        let url = phone.directory.appendingPathComponent("chat.sqlite")
        // Build 6 has the same layout-4 database and numbered link file,
        // without the table added in build 7.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE update_requests", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let store = SQLiteChatStore(url: url, clock: world.clock)
        var configuration = PhoneHost.Configuration()
        configuration.runsTicker = false
        let host = PhoneHost(keys: phone.keys, storage: MemoryLinkStorage(disk: phone.disk), chat: store,
                             factory: world.factory, clock: world.clock, configuration: configuration) { _ in }
        await host.start()
        let migrated = SQLiteChatStore(url: url, clock: world.clock)
        for id in ids.dropLast() { XCTAssertTrue(try migrated.isUpdate(id, scope: scope)) }
        let exportID = try XCTUnwrap(ids.last)
        XCTAssertFalse(try migrated.isUpdate(exportID, scope: scope))
        let line = "Export ready, including /upgrade instructions."
        world.act { _, peer, _ in
            peer.resultFor = { request in (true, "done", [request.requestID == exportID ? line : "Update reply"]) }
        }
        let before = try XCTUnwrap(world.device?.counter)
        world.setOffline(false)
        await until("all migrated results acknowledged") {
            world.clock.advance(seconds: 6)
            await host.tick()
            world.tickAssistants()
            await host.tick()
            return (world.device?.acknowledged ?? 0) >= before + Int64(commands.count)
        }
        await host.stop()
        let expected = try ControlMessage(.result, [
            .init("id", .string(exportID)), .init("ok", .bool(true)), .init("code", .string("done")),
            .init("lines", .array([.string(line)]))
        ])
        guard case .value(let rows) = migrated.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertEqual(rows.map(\.kind), [.control])
        XCTAssertEqual(rows.map(\.text), [expected.encoded()])
    }

    private func checkUpdateReply(_ command: PhoneCommand, unified: Bool, restart: Bool) async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        let body = "reply for \(try XCTUnwrap(command.line))"
        world.act { _, peer, _ in
            if unified { peer.stateSections["status"] = self.status }
            peer.resultFor = { _ in (true, "done", [body]) }
        }
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("status before command") { await phone.snapshot.remote.state?.status != nil }
        let initial = await phone.snapshot
        XCTAssertEqual(initial.remote.state?.status?.updates != nil, unified)
        world.act { _, peer, _ in peer.answerRequests = false }
        let sent = await phone.host.ask(.command(command), tag: UUID(), scope: initial.scope)
        XCTAssertTrue(sent)
        await until("command held") { world.act { _, peer, _ in peer.requests.contains { $0.type == .command } } }
        let id = try XCTUnwrap(world.act { _, peer, _ in peer.requests.first { $0.type == .command }?.requestID })
        world.act { _, peer, _ in peer.answerRequests = true }
        if restart {
            await phone.restart()
            await until("new host has read state") {
                await phone.pass(seconds: 6)
                return await phone.snapshot.remote.state?.status != nil
            }
            let records = await phone.snapshot.remote.records
            XCTAssertTrue(records.isEmpty)
        }
        func reads() -> Int { world.act { _, peer, _ in peer.requests.filter { $0.type == .stateGet }.count } }
        let before = reads()
        let through = try XCTUnwrap(world.device?.counter)
        world.act { _, peer, now in peer.answerHeldRequests(now: now) }
        await until("reply acknowledged and state refreshed") {
            await phone.pass(seconds: 2)
            return (world.device?.acknowledged ?? 0) > through && reads() > before
        }
        await phone.host.stop()
        let scope = try XCTUnwrap(initial.scope)
        let reopened = SQLiteChatStore(url: phone.directory.appendingPathComponent("chat.sqlite"))
        XCTAssertTrue(try reopened.isUpdate(id, scope: scope))
        var wiped = scope
        wiped.wipe += 1
        XCTAssertFalse(try reopened.isUpdate(id, scope: wiped))
        guard case .value(let rows) = reopened.rows(of: scope.assistant) else { return XCTFail("unreadable rows") }
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(rows.contains { $0.text.contains(body) })
    }
}
