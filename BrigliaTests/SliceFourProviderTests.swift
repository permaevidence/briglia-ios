import BrigliaLink
import XCTest

/// The app's fourth slice: providers, keys, servers and Sign in with ChatGPT
/// from the phone (the CLI's stages S9a and S9b). The test peer answers as
/// the CLI's `PhoneLinkService` does at `2ad57185`: a request with a secret
/// with `finishRequest`, a numbered one with `finishEffect`, a question with
/// one numbered `provider_result`.
///
/// **The leak canary.** Every key and sign-in address in these tests carries
/// a marker (`CANARYKEY`) that the computer's side must receive (the
/// positive control) and that must appear nowhere on the phone: not in its
/// files (the link's file, the chat's database and its journal, on disk),
/// not in the host's reports, not in anything the host said for the log.
final class SliceFourProviderTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!

    static let marker = "CANARYKEY"
    /// A fake key: never a real one (synthetic shape).
    static let key = "sk-or-v1-CANARYKEY-0000-fake-key-WXYZ"
    static let address = "http://localhost:1455/auth/callback?code=CANARYKEY-fake-code&state=s1"

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world, realFiles: true)
    }

    override func tearDown() async throws {
        await phone.host.stop()
        phone = nil
        world = nil
    }

    // MARK: Helpers

    private func paired() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        await until("a state document arrived") { await self.phone.snapshot.remote.state != nil }
    }

    private var requests: [ControlMessage] { world.act { _, assistant, _ in assistant.requests } }
    private var secretsReceived: [String] { world.act { _, assistant, _ in assistant.secretsReceived } }

    private func record(_ tag: UUID) async -> RemoteDesk.Record? {
        await phone.snapshot.remote.records.first { $0.tag == tag }
    }

    @discardableResult
    private func ask(_ kind: ProviderAsk.Kind, secret: String? = nil) async -> UUID {
        let tag = UUID()
        let scope = await phone.snapshot.scope
        let asked = await phone.host.ask(.provider(ProviderAsk(kind: kind)), secret: secret.flatMap(PhoneSecret.init), tag: tag, scope: scope)
        XCTAssertTrue(asked, "the request was not asked")
        return tag
    }

    private func answered(_ tag: UUID) async -> RemoteDesk.Record? {
        await until("answered") {
            await self.phone.pass(seconds: 1)
            return await self.record(tag).map { $0.phase != .waiting } ?? false
        }
        return await record(tag)
    }

    /// Every byte the phone wrote under its directory (the link's file, the
    /// chat's database, its journal), and every place a report or a log line
    /// of the host could hold the marker.
    private func assertNoMarkerOnThePhone(_ file: StaticString = #filePath, line: UInt = #line) async {
        let marker = Array(Self.marker.utf8)
        var scanned = 0
        if let walker = FileManager.default.enumerator(at: phone.directory, includingPropertiesForKeys: nil) {
            for case let url as URL in walker {
                guard let data = try? Data(contentsOf: url) else { continue }
                scanned += 1
                XCTAssertNil(Data(data).range(of: Data(marker)), "the marker is in \(url.lastPathComponent)", file: file, line: line)
            }
        }
        XCTAssertGreaterThan(scanned, 0, "no file of the phone was scanned", file: file, line: line)
        let snapshot = await phone.snapshot
        XCTAssertFalse(String(describing: snapshot).contains(Self.marker), "the marker is in the host's report", file: file, line: line)
        var dumped = ""
        dump(snapshot, to: &dumped)
        XCTAssertFalse(dumped.contains(Self.marker), "the marker is in a dump of the host's report", file: file, line: line)
        XCTAssertFalse(phone.recorder.problems.contains { $0.contains(Self.marker) }, "the marker is in a log line", file: file, line: line)
        let rows = await phone.rows
        XCTAssertFalse(rows.contains { $0.text.contains(Self.marker) }, "the marker is in the chat", file: file, line: line)
    }

    // MARK: S1 to S4. The requests themselves

    /// S4-S1. Each request is the closed schema's, with the secret in its
    /// own field only.
    func testEachRequestIsTheComputersShape() throws {
        let secret = try XCTUnwrap(PhoneSecret(Self.key))
        let add = try XCTUnwrap(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil)).message(id: "k1", secret: secret))
        XCTAssertEqual(add.type, .keyAdd)
        XCTAssertEqual(add.text("key"), Self.key)
        XCTAssertEqual(add.requestClass, .secretMutation)
        let replace = try XCTUnwrap(ProviderAsk(kind: .keyReplace(provider: "opencode", model: "kimi", revision: "r1-ab")).message(id: "k2", secret: secret))
        XCTAssertEqual(replace.value("expect")?.member("revision")?.stringValue, "r1-ab")
        XCTAssertEqual(replace.text("model"), "kimi")
        let check = try XCTUnwrap(ProviderAsk(kind: .serverCheck(address: "http://127.0.0.1:8080/v1")).message(id: "k3", secret: nil))
        XCTAssertEqual(check.requestClass, .inquiry)
        let keyedCheck = try XCTUnwrap(ProviderAsk(kind: .serverCheck(address: "http://127.0.0.1:8080/v1")).message(id: "k4", secret: secret))
        XCTAssertEqual(keyedCheck.requestClass, .secretInquiry)
        let save = try XCTUnwrap(ProviderAsk(kind: .serverSave(
            server: "s1", basis: .init(address: "http://a/v1", revision: "r1-cd"), name: "Box", address: "http://b/v1", model: "m",
            responses: false)).message(id: "k5", secret: nil))
        XCTAssertEqual(save.requestClass, .mutation)
        XCTAssertEqual(save.value("expect")?.member("revision")?.stringValue, "r1-cd")
        let remove = try XCTUnwrap(ProviderAsk(kind: .remove(provider: nil, server: "s1", revision: "r1-cd")).message(id: "k6", secret: nil))
        XCTAssertEqual(remove.type, .removal)
        let finish = try XCTUnwrap(ProviderAsk(kind: .signIn(action: "finish", attempt: "a1", login: nil))
            .message(id: "k7", secret: try XCTUnwrap(PhoneSecret(Self.address))))
        XCTAssertEqual(finish.text("address"), Self.address)
        XCTAssertEqual(finish.requestClass, .secretMutation)
        let use = try XCTUnwrap(ProviderAsk(kind: .signIn(action: "use", attempt: nil, login: .init(client: "c1", generation: 7))).message(id: "k8", secret: nil))
        XCTAssertEqual(use.value("expect")?.member("generation")?.integerValue, 7)
        let computer = try XCTUnwrap(ProviderAsk(kind: .computerLogin(action: "logout", generation: 3)).message(id: "k9", secret: nil))
        XCTAssertEqual(computer.value("expect")?.member("route")?.stringValue, "computer")
    }

    /// S4-S2. A secret is required where the computer needs one, refused
    /// where it does not belong, and never sent inside another field.
    func testSecretRules() throws {
        let secret = try XCTUnwrap(PhoneSecret(Self.key))
        XCTAssertNil(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil)).message(id: "x1", secret: nil), "a key request without a key")
        XCTAssertNil(ProviderAsk(kind: .remove(provider: "openrouter", server: nil, revision: "r")).message(id: "x2", secret: secret),
                     "a secret on a request that takes none")
        XCTAssertNil(ProviderAsk(kind: .signIn(action: "start", attempt: nil, login: nil)).message(id: "x3", secret: secret))
        XCTAssertNil(ProviderAsk(kind: .serverSave(server: nil, basis: nil, name: "x " + Self.key, address: "http://a/v1", model: "m", responses: false))
            .message(id: "x4", secret: secret), "a key typed into the name was sent")
        XCTAssertNil(ProviderAsk(kind: .keyAdd(provider: "opencode", model: Self.key)).message(id: "x5", secret: secret),
                     "a key typed into the model was sent")
        XCTAssertNil(ProviderAsk(kind: .serverSave(server: nil, basis: nil, name: "Box", address: "http://a/v1", model: "m", responses: true))
            .message(id: "x6", secret: nil), "Responses without a key")
        XCTAssertNil(ProviderAsk(kind: .keyAdd(provider: "anthropic", model: nil)).message(id: "x7", secret: secret))
        XCTAssertNil(ProviderAsk(kind: .keyAdd(provider: "openai", model: nil)).message(id: "x8", secret: secret), "the OpenAI API needs a model")
        XCTAssertNil(ProviderAsk(kind: .signIn(action: "finish", attempt: nil, login: nil)).message(id: "x9", secret: secret))
    }

    /// S4-S3. A secret never prints.
    func testSecretNeverPrints() throws {
        let secret = try XCTUnwrap(PhoneSecret(Self.key))
        XCTAssertFalse(String(describing: secret).contains(Self.marker))
        XCTAssertFalse("\(secret)".contains(Self.marker))
        XCTAssertFalse(String(reflecting: secret).contains(Self.marker))
        var dumped = ""
        dump(secret, to: &dumped)
        XCTAssertFalse(dumped.contains(Self.marker))
        XCTAssertEqual(secret.lastFour, "WXYZ")
        XCTAssertNil(try XCTUnwrap(PhoneSecret("short")).lastFour, "four characters of a short key are shown")
        XCTAssertNil(PhoneSecret("   "))
    }

    /// S4-S4. What the document says of keys: never more than four
    /// characters; logins, a sign-in, servers.
    func testDocumentOfProvidersAndServers() throws {
        let message = try ControlMessage(.state, [
            .init("id", .string("d1")), .init("v", .integer(1)),
            .init("sections", .object([
                .init("providers", .object([.init("list", .array([
                    .object([
                        .init("id", .string("openrouter")), .init("configured", .bool(true)), .init("active", .bool(true)),
                        .init("name", .string("OpenRouter")), .init("revision", .string("r1-aa")), .init("key_set", .bool(true)),
                        .init("key_last4", .string("WXYZ")), .init("pending", .bool(false)),
                    ]),
                    .object([
                        .init("id", .string("opencode")), .init("configured", .bool(true)), .init("key_set", .bool(true)),
                        .init("key_last4", .string("more-than-four")),
                    ]),
                    .object([
                        .init("id", .string("chatgpt")), .init("configured", .bool(true)),
                        .init("logins", .array([.object([
                            .init("route", .string("official")), .init("client", .string("c1")), .init("generation", .integer(9)),
                            .init("login", .string("signed_in")), .init("selected", .bool(true)), .init("plan", .string("ok")),
                        ])])),
                        .init("signin", .object([.init("attempt", .string("a1")), .init("state", .string("waiting")),
                                                 .init("url", .string("https://auth.example.invalid/x"))])),
                    ]),
                ]))])),
                .init("servers", .object([.init("list", .array([.object([
                    .init("id", .string("s1")), .init("name", .string("Box")), .init("address", .string("http://192.168.1.2:8080/v1")),
                    .init("model", .string("m")), .init("protocol", .string("chat")), .init("key_set", .bool(false)),
                    .init("revision", .string("r1-ss")), .init("active", .bool(false)),
                ])]))])),
            ])),
        ])
        let state = try XCTUnwrap(RemoteState.read(message))
        let openRouter = try XCTUnwrap(state.providers?.first { $0.id == "openrouter" })
        XCTAssertEqual(openRouter.keyLastFour, "WXYZ")
        XCTAssertEqual(openRouter.revision, "r1-aa")
        XCTAssertNil(state.providers?.first { $0.id == "opencode" }?.keyLastFour, "more than four characters of a key are shown")
        let chatGPT = try XCTUnwrap(state.providers?.first { $0.id == "chatgpt" })
        XCTAssertEqual(chatGPT.logins.first?.generation, 9)
        XCTAssertEqual(chatGPT.signIn?.attempt, "a1")
        XCTAssertEqual(state.servers?.first?.revision, "r1-ss")
        let unreadable = try ControlMessage(.state, [
            .init("id", .string("d2")), .init("v", .integer(1)),
            .init("sections", .object([.init("servers", .object([.init("unreadable", .bool(true))]))])),
        ])
        XCTAssertEqual(RemoteState.read(unreadable)?.serversUnreadable, true)
    }

    // MARK: H1 to H8. The host against the peer, and the canary

    /// S4-H1. A key: the computer receives it (the positive control); the
    /// answer comes back on its press; the marker is nowhere on the phone.
    func testKeyReachesTheComputerAndNothingOnThePhone() async throws {
        try await paired()
        let tag = await ask(.keyAdd(provider: "openrouter", model: nil), secret: Self.key)
        let record = await answered(tag)
        XCTAssertEqual(record?.phase, .done(ok: true, code: "applied", lines: []))
        XCTAssertEqual(record?.reply?.status, "applied")
        XCTAssertEqual(secretsReceived, [Self.key], "the key did not reach the computer: the canary proves nothing")
        guard case .provider(let kept)? = record?.ask else { return XCTFail("the request was not kept") }
        XCTAssertTrue(kept.keyed)
        XCTAssertEqual(kept.lastFour, "WXYZ")
        await assertNoMarkerOnThePhone()
    }

    /// S4-H2. No session: a key is not sent at all, the press says so, and
    /// nothing reaches the computer later (no secret waits for a connection).
    func testKeyIsNotSentWithoutASession() async throws {
        try await paired()
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await !self.phone.snapshot.reconciled }
        let tag = await ask(.keyAdd(provider: "openrouter", model: nil), secret: Self.key)
        let phase = await record(tag)?.phase
        XCTAssertEqual(phase, .notSent)
        world.setOffline(false)
        await until("the session is open again") {
            await self.phone.pass(seconds: 6)
            return await self.phone.snapshot.reconciled
        }
        await phone.pass(seconds: 30)
        XCTAssertTrue(secretsReceived.isEmpty, "a key reached the computer after it was said not to be sent")
        await assertNoMarkerOnThePhone()
    }

    /// S4-H3. A server check is a question: its models come back; with no
    /// answer it says "no answer" in time.
    func testServerCheckAnswersOrSaysNoAnswer() async throws {
        try await paired()
        let tag = await ask(.serverCheck(address: "http://127.0.0.1:8080/v1"), secret: Self.key)
        let record = await answered(tag)
        XCTAssertEqual(record?.phase, .done(ok: true, code: "checked", lines: []))
        XCTAssertEqual(record?.reply?.models, ["mock-model"])
        XCTAssertEqual(record?.reply?.serverProtocol, "chat")
        world.act { _, assistant, _ in assistant.answerRequests = false }
        let silent = await ask(.serverCheck(address: "http://127.0.0.1:8080/v1"))
        await phone.pass(seconds: Double(RemoteDesk.inquiryMilliseconds) / 1000 + 1)
        let phase = await self.record(silent)?.phase
        XCTAssertEqual(phase, .noAnswer)
        await assertNoMarkerOnThePhone()
    }

    /// S4-H4. Sign in with ChatGPT: start gives the attempt and the address
    /// to open; finish carries the address the browser ended on, which the
    /// computer receives and the phone keeps nowhere.
    func testSignInStartAndFinish() async throws {
        try await paired()
        let start = await answered(await ask(.signIn(action: "start", attempt: nil, login: nil)))
        XCTAssertEqual(start?.reply?.signIn?.attempt, "attempt-1")
        XCTAssertEqual(start?.reply?.signIn?.url, "https://auth.example.invalid/authorize?x=1")
        let finish = await answered(await ask(.signIn(action: "finish", attempt: "attempt-1", login: nil), secret: Self.address))
        XCTAssertEqual(finish?.phase, .done(ok: true, code: "applied", lines: []))
        XCTAssertEqual(secretsReceived, [Self.address])
        let sent = requests.filter { $0.type == .signIn }.map { $0.text("action") }
        XCTAssertEqual(sent, ["start", "finish"])
        await assertNoMarkerOnThePhone()
    }

    /// S4-H5. A removal and a replacement carry the revision of the
    /// document; a refusal comes back with its code.
    func testRemovalAndReplacementCarryTheRevision() async throws {
        try await paired()
        world.act { _, assistant, _ in assistant.providerFor = { _ in (false, "stale", nil, nil) } }
        let removed = await answered(await ask(.remove(provider: "openrouter", server: nil, revision: "r1-doc")))
        XCTAssertEqual(removed?.phase, .done(ok: false, code: "stale", lines: []))
        let replaced = await answered(await ask(.keyReplace(provider: "openrouter", model: nil, revision: "r1-doc"), secret: Self.key))
        XCTAssertEqual(replaced?.phase, .done(ok: false, code: "stale", lines: []))
        let sent = requests.filter { [.removal, .keyReplace].contains($0.type) }
        XCTAssertEqual(sent.map { $0.value("expect")?.member("revision")?.stringValue }, ["r1-doc", "r1-doc"])
        await assertNoMarkerOnThePhone()
    }

    /// S4-H6. A request with a secret whose answer is lost: the link sends
    /// it again until answered (the computer answers a resend from its
    /// record); the phone still keeps it nowhere.
    func testKeyRequestIsSentAgainUntilAnswered() async throws {
        try await paired()
        world.act { _, assistant, _ in assistant.answerRequests = false }
        let tag = await ask(.keyAdd(provider: "openrouter", model: nil), secret: Self.key)
        await until("the computer has it") { !self.secretsReceived.isEmpty }
        // Unanswered past the link's first retry delays: BrigliaLink keeps it
        // in memory and repeats it (its own self-check covers the repeats);
        // the record still waits.
        await phone.pass(seconds: 30)
        let waiting = await record(tag)
        XCTAssertEqual(waiting?.phase, .waiting)
        world.act { _, assistant, now in assistant.answerHeldRequests(now: now) }
        let record = await answered(tag)
        XCTAssertEqual(record?.phase, .done(ok: true, code: "applied", lines: []))
        await assertNoMarkerOnThePhone()
    }

    /// S4-H7. A secret is refused on a request that takes none, and a
    /// request that needs one is not asked without it: nothing is sent.
    func testSecretRulesAtTheHost() async throws {
        try await paired()
        let scope = await phone.snapshot.scope
        let withSecret = await phone.host.ask(.command(.spend), secret: PhoneSecret(Self.key), tag: UUID(), scope: scope)
        XCTAssertFalse(withSecret)
        let without = await phone.host.ask(.provider(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil))), tag: UUID(), scope: scope)
        XCTAssertFalse(without)
        await phone.pass(seconds: 2)
        XCTAssertTrue(requests.filter { $0.type == .keyAdd || $0.type == .command }.isEmpty)
        XCTAssertTrue(secretsReceived.isEmpty)
    }

    /// S4-H8. A server saved with a key, then one without: the first is a
    /// request with a secret (its record), the second numbered.
    func testServerSaveWithAndWithoutKey() async throws {
        try await paired()
        let keyed = await answered(await ask(.serverSave(
            server: nil, basis: nil, name: "Box", address: "http://192.168.1.2:8080/v1", model: "mock-model", responses: true), secret: Self.key))
        XCTAssertEqual(keyed?.phase, .done(ok: true, code: "applied", lines: []))
        let plain = await answered(await ask(.serverSave(
            server: "box", basis: .init(address: "http://192.168.1.2:8080/v1", revision: "r1-ss"), name: "Box",
            address: "http://192.168.1.3:8080/v1", model: "mock-model", responses: false)))
        XCTAssertEqual(plain?.phase, .done(ok: true, code: "applied", lines: []))
        XCTAssertEqual(secretsReceived, [Self.key])
        await assertNoMarkerOnThePhone()
    }
}
