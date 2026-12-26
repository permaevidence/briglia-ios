import BrigliaLink
import Darwin
import Foundation
import SQLite3
import XCTest

final class LegacyChatUpgradeTests: XCTestCase {
    private enum Fault: Error { case fixture, interrupted }
    private struct Clock: LinkClock {
        func now() -> LinkTime { LinkTime(milliseconds: 2_000_000_000) }
    }

    private let scope = ChatScope(
        assistant: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
        device: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5", wipe: 2)
    private let computer = "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9"
    private var owner: AssistantJournal.Owner { .init(scope: scope, pairing: 3) }
    private var file: LinkFileProbe.Contents {
        .init(assistant: scope.assistant, paired: true, generation: scope.wipe, have: 5, nextNumber: 8)
    }

    // Independent historical DDL, including SQLite's rename of the digest table.
    private static let rows = """
        CREATE TABLE rows (position INTEGER PRIMARY KEY AUTOINCREMENT, assistant TEXT NOT NULL,
            device TEXT NOT NULL, wipe INTEGER NOT NULL, local_id TEXT NOT NULL UNIQUE,
            direction TEXT NOT NULL, number INTEGER, item_id TEXT NOT NULL, role TEXT NOT NULL,
            kind TEXT NOT NULL, body TEXT NOT NULL, sent_at INTEGER NOT NULL, state TEXT NOT NULL, code TEXT);
        CREATE UNIQUE INDEX rows_incoming ON rows (assistant, device, wipe, number) WHERE number IS NOT NULL;
        CREATE INDEX rows_item ON rows (assistant, item_id);
        """
    private static let registry = """
        CREATE TABLE chats (assistant TEXT PRIMARY KEY, name TEXT NOT NULL, used INTEGER NOT NULL);
        CREATE TABLE duties (assistant TEXT PRIMARY KEY);
        """
    private static let six = rows + registry + """
        CREATE TABLE purges (assistant TEXT PRIMARY KEY, wipe INTEGER NOT NULL);
        PRAGMA user_version=4;
        """
    private static let draft = "CREATE TABLE update_requests (digest TEXT PRIMARY KEY) WITHOUT ROWID;"
    private static let seven = six + draft + """
        ALTER TABLE update_requests RENAME TO update_import;
        CREATE TABLE update_requests (digest TEXT PRIMARY KEY, assistant TEXT NOT NULL, device TEXT NOT NULL,
            wipe INTEGER NOT NULL, created INTEGER NOT NULL, request INTEGER NOT NULL, reply INTEGER);
        CREATE INDEX update_scope ON update_requests (assistant, device, wipe);
        """
    private static let operations = """
        CREATE TABLE IF NOT EXISTS assistant_operations (
            assistant TEXT NOT NULL, device TEXT NOT NULL, wipe INTEGER NOT NULL,
            pairing INTEGER NOT NULL, journal TEXT NOT NULL,
            PRIMARY KEY (assistant, device, wipe, pairing)
        ) WITHOUT ROWID;
        """
    private static let binding = """
        CREATE TABLE IF NOT EXISTS assistant_binding (
            assistant TEXT NOT NULL PRIMARY KEY, device TEXT NOT NULL, computer TEXT NOT NULL, identity TEXT NOT NULL
        ) WITHOUT ROWID;
        """
    private static let assistantCount = """
        SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('assistant_operations','assistant_binding')
        """
    private static let importCount = "SELECT count(*) FROM sqlite_master WHERE name='update_import'"
    private static let expiredCount = "SELECT count(*) FROM update_requests WHERE request=1 AND reply=0"
    private static let catalog = """
        SELECT type,name,tbl_name,rootpage,sql FROM sqlite_master
        WHERE name NOT IN ('assistant_operations','assistant_binding') ORDER BY name
        """

    private var incomingID: String { StableID.make("in", scope.assistant, scope.device, "2", "5") }
    private var history: String {
        """
        INSERT INTO rows VALUES (5,'\(scope.assistant)','\(scope.device)',2,'00000000-0000-4000-8000-000000000001',
            'out',NULL,'0123456789abcdef','user','text','Sent',10,'accepted',NULL);
        INSERT INTO rows VALUES (9,'\(scope.assistant)','\(scope.device)',2,'\(incomingID)',
            'in',5,'answer','assistant','text','Hi'||char(0)||'è',20,'shown',NULL);
        UPDATE sqlite_sequence SET seq=41 WHERE name='rows';
        """
    }
    private func digest(_ id: String) -> String {
        StableID.make("upgrade", scope.assistant, scope.device, "2", id)
    }
    private var receipts: String {
        """
        DROP TABLE update_import;
        INSERT INTO update_requests VALUES
            ('\(digest("expired"))','\(scope.assistant)','\(scope.device)',2,1,1,0),
            ('\(digest("recent"))','\(scope.assistant)','\(scope.device)',2,1999999999,2,0),
            ('\(digest("waiting"))','\(scope.assistant)','\(scope.device)',2,1,3,NULL),
            ('\(digest("replay"))','\(scope.assistant)','\(scope.device)',2,1,4,6);
        """
    }

    private func location() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw Fault.fixture }
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("chat.sqlite")
    }

    private func withDatabase(_ url: URL, create: Bool = false, _ body: (OpaquePointer) throws -> Void) throws {
        var db: OpaquePointer?
        defer { if let db { XCTAssertEqual(sqlite3_close(db), SQLITE_OK) } }
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let handle = db else { throw Fault.fixture }
        try body(handle)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Fault.fixture }
    }

    private func fixture(_ sql: String) throws -> URL {
        let url = try location()
        try withDatabase(url, create: true) { db in
            try execute(db, "PRAGMA journal_mode=WAL; BEGIN IMMEDIATE; \(sql) COMMIT;")
        }
        return url
    }

    private func query(_ db: OpaquePointer, _ sql: String) throws -> [[String?]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Fault.fixture }
        defer { sqlite3_finalize(statement) }
        var rows: [[String?]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw Fault.fixture }
            rows.append((0..<sqlite3_column_count(statement)).map { column -> String? in
                guard let bytes = sqlite3_column_text(statement, column) else { return nil }
                return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
            })
        }
    }

    private func checkHistory(_ store: SQLiteChatStore) throws {
        guard case .value(let rows) = store.rows(of: scope.assistant) else {
            XCTFail("Unreadable chat")
            throw Fault.fixture
        }
        XCTAssertEqual(rows, [
            ChatRow(localID: "00000000-0000-4000-8000-000000000001", scope: scope, direction: .outgoing,
                    number: nil, itemID: "0123456789abcdef", role: "user", kind: .text, text: "Sent", sentAt: 10,
                    state: .accepted, code: nil),
            ChatRow(localID: incomingID, scope: scope, direction: .incoming, number: 5, itemID: "answer",
                    role: "assistant", kind: .text, text: "Hi\u{0}è", sentAt: 20, state: .shown, code: nil)
        ])
    }

    func testBuildSevenWithPendingImportAddsOnlyTwoTablesAndKeepsSequenceAndReplay() throws {
        let url = try fixture(Self.seven + history + """
            INSERT INTO chats VALUES ('\(scope.assistant)','Desk',22);
            """)
        try withDatabase(url) { db in
            let catalog = try query(db, Self.catalog)
            let oldRows = try query(db, "SELECT * FROM rows ORDER BY position")
            let store = SQLiteChatStore(url: url, clock: Clock())
            try checkHistory(store)
            guard case .value(let chats) = store.known() else { return XCTFail("Unreadable registry") }
            XCTAssertEqual(chats, [KnownChat(assistant: scope.assistant, name: "Desk", used: 22)])
            XCTAssertEqual(try query(db, Self.catalog), catalog)
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, Self.importCount), [["1"]])
            XCTAssertEqual(try query(db, "PRAGMA user_version"), [["4"]])
            XCTAssertEqual(try query(db, "SELECT * FROM sqlite_sequence"), [["rows","41"]])
            XCTAssertEqual(try query(db, "SELECT * FROM rows ORDER BY position"), oldRows)
            var replay = ChatRow(localID: "new", scope: scope, direction: .incoming, number: 5, itemID: "new",
                                 role: "assistant", kind: .text, text: "Replay", sentAt: 30, state: .shown, code: nil)
            try store.add(replay)
            try checkHistory(store)
            replay.number = 6
            try store.add(replay)
            // An ignored AUTOINCREMENT insert can consume a sequence value.
            XCTAssertEqual(try query(db, "SELECT position > 41 FROM rows WHERE local_id='new'"), [["1"]])
        }
        let reopened = SQLiteChatStore(url: url, clock: Clock())
        guard case .value(let rows) = reopened.rows(of: scope.assistant) else { return XCTFail("Unreadable restart") }
        XCTAssertEqual(rows.map(\.number), [nil, 5, 6])
    }

    func testReconciledBuildSevenPrunesOnlyExpiredSettledReceiptsAndKeepsDuties() throws {
        let url = try fixture(Self.seven + history + receipts + """
            INSERT INTO duties VALUES ('other');
            INSERT INTO purges VALUES ('other',7);
            """)
        try withDatabase(url) { db in
            let catalog = try query(db, Self.catalog)
            let kept = try query(db, "SELECT * FROM update_requests WHERE request<>1 ORDER BY request")
            let store = SQLiteChatStore(url: url, clock: Clock())
            try checkHistory(store)
            XCTAssertEqual(try query(db, Self.catalog), catalog)
            XCTAssertEqual(try query(db, Self.importCount), [["0"]])
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, "SELECT * FROM update_requests ORDER BY request"), kept)
            guard case .value(let duties) = store.owed(), case .value(let purges) = store.purges() else {
                return XCTFail("Unreadable duties")
            }
            XCTAssertEqual(duties, ["other"])
            XCTAssertEqual(purges, [Purge(assistant: "other", before: 7)])
            for id in ["recent", "waiting", "replay"] { XCTAssertTrue(try store.isUpdate(id, scope: scope)) }
            XCTAssertFalse(try store.isUpdate("expired", scope: scope))
            XCTAssertTrue(try store.recordUpdateReply("waiting", number: 7, scope: scope))
            try store.reconcileUpdates(file, scope: scope, adding: nil)
            XCTAssertEqual(try query(db, "SELECT request,reply FROM update_requests ORDER BY request"),
                           [["2","0"],["3","7"],["4","6"]])
        }
        XCTAssertTrue(try SQLiteChatStore(url: url, clock: Clock()).isUpdate("replay", scope: scope))
    }

    func testPendingDigestRemainsUntilScopedReconciliation() throws {
        let url = try fixture(Self.seven + history + "INSERT INTO update_import VALUES ('\(digest("pending"))');")
        let store = SQLiteChatStore(url: url, clock: Clock())
        try checkHistory(store)
        XCTAssertFalse(try store.isUpdate("pending", scope: scope))
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, "SELECT digest FROM update_import"), [[digest("pending")]])
            var invalid = file
            invalid.generation += 1
            XCTAssertThrowsError(try store.reconcileUpdates(invalid, scope: scope, adding: nil))
            XCTAssertEqual(try query(db, "SELECT digest FROM update_import"), [[digest("pending")]])
            try store.reconcileUpdates(file, scope: scope, adding: nil)
            XCTAssertEqual(try query(db, Self.importCount), [["0"]])
            XCTAssertTrue(try store.isUpdate("pending", scope: scope))
            XCTAssertFalse(try store.isUpdate("pending", scope: .init(assistant: scope.assistant, device: "other", wipe: 2)))
        }
    }

    func testInterruptedOperationsOnlyKeepsPairingScopedJournal() throws {
        let url = try fixture(Self.seven + history + Self.operations + """
            INSERT INTO assistant_operations VALUES ('\(scope.assistant)','\(scope.device)',2,3,
                '{"revision":9,"attempts":[]}');
            """)
        try withDatabase(url) { db in
            let journal = try query(db, "SELECT * FROM assistant_operations")
            let store = SQLiteChatStore(url: url, clock: Clock())
            XCTAssertEqual(try store.assistantJournal(owner).revision, 9)
            XCTAssertEqual(try store.assistantJournal(.init(scope: scope, pairing: 4)).revision, 0)
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, "SELECT * FROM assistant_operations"), journal)
            try checkHistory(store)
        }
        XCTAssertEqual(try SQLiteChatStore(url: url, clock: Clock()).assistantJournal(owner).revision, 9)
    }

    func testInterruptedBindingOnlyKeepsDevicePin() throws {
        let identity = try AssistantIdentity(id: "desk", generation: "one", key: LinkPublicKey(hex: scope.assistant))
        let url = try fixture(Self.seven + history + Self.binding + """
            INSERT INTO assistant_binding VALUES ('\(scope.assistant)','\(scope.device)','\(computer)','\(identity.json.encoded())');
            """)
        try withDatabase(url) { db in
            let pin = try query(db, "SELECT * FROM assistant_binding")
            let store = SQLiteChatStore(url: url, clock: Clock())
            let journal = try store.assistantJournal(owner)
            XCTAssertEqual(journal.identity, identity)
            XCTAssertEqual(journal.computer?.hex, computer)
            var other = scope
            other.device = computer
            XCTAssertNil(try store.assistantJournal(.init(scope: other, pairing: 3)).identity)
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, "SELECT * FROM assistant_binding"), pin)
            try checkHistory(store)
        }
        XCTAssertEqual(try SQLiteChatStore(url: url, clock: Clock()).assistantJournal(owner).identity, identity)
    }

    func testFailureAfterFirstCreateRollsBackBeforeRetryOnSameStore() throws {
        let url = try fixture(Self.seven + history + receipts)
        try withDatabase(url) { reader in
            let original = try query(reader, "SELECT * FROM update_requests ORDER BY request")
            let schema = try query(reader, "PRAGMA schema_version")
            let store = SQLiteChatStore(url: url, clock: Clock())
            var calls = 0
            store.didCreateAssistantTable = { writer in
                calls += 1
                XCTAssertEqual(sqlite3_get_autocommit(writer), 0)
                XCTAssertEqual(try self.query(writer, Self.assistantCount), [["1"]])
                XCTAssertEqual(try self.query(reader, Self.assistantCount), [["0"]])
                XCTAssertEqual(try self.query(writer, Self.expiredCount), [["1"]])
                throw Fault.interrupted
            }
            XCTAssertThrowsError(try store.assistantJournal(owner)) { error in
                guard case Fault.interrupted = error else { return XCTFail("Did not reach first CREATE") }
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(try query(reader, "PRAGMA schema_version"), schema)
            XCTAssertEqual(try query(reader, Self.assistantCount), [["0"]])
            XCTAssertEqual(try query(reader, "SELECT * FROM update_requests ORDER BY request"), original)
            store.didCreateAssistantTable = nil
            try checkHistory(store)
            XCTAssertEqual(try query(reader, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(reader, Self.expiredCount), [["0"]])
        }
    }

    func testSQLiteCommitVetoRollsBackBothCreatesAndReceiptsAcrossRestart() throws {
        let url = try fixture(Self.seven + history + receipts)
        do {
            let store = SQLiteChatStore(url: url, clock: Clock())
            var counts: [[[String?]]] = []
            store.didCreateAssistantTable = { writer in
                XCTAssertEqual(sqlite3_get_autocommit(writer), 0)
                counts.append(try self.query(writer, Self.assistantCount))
                XCTAssertEqual(try self.query(writer, Self.expiredCount), [["1"]])
                if counts.count == 2 {
                    // This connection alone rejects the actual COMMIT.
                    _ = sqlite3_commit_hook(writer, { _ in 1 }, nil)
                }
            }
            XCTAssertThrowsError(try store.isUpdate("recent", scope: scope)) { error in
                XCTAssertEqual((error as? SQLiteChatStore.Failure)?.code, SQLITE_CONSTRAINT)
            }
            XCTAssertEqual(counts, [[["1"]], [["2"]]])
        }
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, Self.assistantCount), [["0"]])
            XCTAssertEqual(try query(db, Self.expiredCount), [["1"]])
            XCTAssertEqual(try query(db, "SELECT count(*) FROM update_requests"), [["4"]])
            XCTAssertEqual(try query(db, "PRAGMA user_version"), [["4"]])
            XCTAssertEqual(try query(db, "SELECT * FROM sqlite_sequence"), [["rows","41"]])
        }
        let reopened = SQLiteChatStore(url: url, clock: Clock())
        try checkHistory(reopened)
        XCTAssertTrue(try reopened.isUpdate("replay", scope: scope))
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, Self.expiredCount), [["0"]])
        }
    }

    func testFailedCleanupLeavesCommittedPairAndRetriesExpiryOnRestart() throws {
        let url = try fixture(Self.seven + history + receipts)
        do {
            let store = SQLiteChatStore(url: url, clock: Clock())
            store.didCreateAssistantTable = { writer in
                // Permit schema commit, but refuse the subsequent expiry.
                guard try self.query(writer, Self.assistantCount) == [["2"]] else { return }
                let result = sqlite3_set_authorizer(writer, { _, action, _, _, _, _ in
                    action == SQLITE_DELETE ? SQLITE_DENY : SQLITE_OK
                }, nil)
                XCTAssertEqual(result, SQLITE_OK)
            }
            XCTAssertThrowsError(try store.assistantJournal(owner)) { error in
                XCTAssertEqual((error as? SQLiteChatStore.Failure)?.code, SQLITE_AUTH)
            }
        }
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, Self.expiredCount), [["1"]])
            let store = SQLiteChatStore(url: url, clock: Clock())
            store.didCreateAssistantTable = { _ in XCTFail("Repeated committed DDL") }
            try checkHistory(store)
            XCTAssertEqual(try query(db, Self.expiredCount), [["0"]])
            XCTAssertTrue(try store.isUpdate("waiting", scope: scope))
        }
    }

    func testInterruptedRepairKeepsOriginalTableAndImportOnFailure() throws {
        let url = try fixture(Self.seven + history + Self.operations + """
            INSERT INTO assistant_operations VALUES ('\(scope.assistant)','\(scope.device)',2,3,'{"revision":7,"attempts":[]}');
            INSERT INTO update_import VALUES ('\(digest("old"))');
            """)
        do {
            let store = SQLiteChatStore(url: url, clock: Clock())
            store.didCreateAssistantTable = { writer in
                XCTAssertEqual(try self.query(writer, Self.assistantCount), [["2"]])
                throw Fault.interrupted
            }
            guard case .unreadable = store.rows(of: scope.assistant) else { return XCTFail("Failed open returned a chat") }
        }
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, Self.assistantCount), [["1"]])
            XCTAssertEqual(try query(db, "SELECT journal FROM assistant_operations"), [["{\"revision\":7,\"attempts\":[]}"]])
            XCTAssertEqual(try query(db, "SELECT digest FROM update_import"), [[digest("old")]])
        }
        XCTAssertEqual(try SQLiteChatStore(url: url, clock: Clock()).assistantJournal(owner).revision, 7)
    }

    func testWriterLockRefusesUpgradeButDoesNotBlockCurrentReadWithoutExpiry() throws {
        let url = try fixture(Self.seven + history + receipts)
        try withDatabase(url) { writer in
            try execute(writer, "BEGIN IMMEDIATE")
            let store = SQLiteChatStore(url: url, clock: Clock())
            XCTAssertThrowsError(try store.assistantJournal(owner)) { error in
                XCTAssertEqual((error as? SQLiteChatStore.Failure)?.code, SQLITE_BUSY)
            }
            XCTAssertEqual(try query(writer, Self.assistantCount), [["0"]])
            XCTAssertEqual(try query(writer, Self.expiredCount), [["1"]])
            try execute(writer, "ROLLBACK")
            try checkHistory(store)
            XCTAssertEqual(try query(writer, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(writer, Self.expiredCount), [["0"]])
            try execute(writer, "BEGIN IMMEDIATE")
            let current = SQLiteChatStore(url: url, clock: Clock())
            current.didCreateAssistantTable = { _ in XCTFail("Repeated DDL") }
            try checkHistory(current)
            XCTAssertTrue(try current.isUpdate("waiting", scope: scope))
            try execute(writer, "ROLLBACK")
        }
    }

    func testConflictingAssistantObjectsAndMalformedKeysLeaveDatabaseUntouched() throws {
        for conflict in [
            "CREATE VIEW assistant_binding AS SELECT * FROM chats;",
            "CREATE INDEX assistant_operations ON chats(used);",
            "CREATE TRIGGER assistant_binding AFTER INSERT ON chats BEGIN SELECT 1; END;",
            "CREATE TABLE Assistant_Operations (journal TEXT);",
            "CREATE TABLE assistant_operations (assistant TEXT); INSERT INTO assistant_operations VALUES ('retained');",
            Self.operations + Self.binding.replacingOccurrences(of: "PRIMARY KEY, device TEXT NOT NULL",
                                                               with: ", device TEXT NOT NULL PRIMARY KEY"),
            Self.binding + Self.operations.replacingOccurrences(of: "wipe, pairing)", with: "pairing, wipe)"),
            Self.operations.replacingOccurrences(of: " WITHOUT ROWID", with: ""),
            Self.binding.replacingOccurrences(of: "identity TEXT NOT NULL", with: "identity TEXT"),
            Self.operations + Self.binding + "CREATE TRIGGER t AFTER DELETE ON update_requests BEGIN DELETE FROM rows; END;"
        ] {
            let url = try fixture(Self.seven + history + receipts + conflict)
            try withDatabase(url) { db in
                let schema = try query(db, "SELECT * FROM sqlite_master ORDER BY type,name")
                let updates = try query(db, "SELECT * FROM update_requests ORDER BY request")
                let rows = try query(db, "SELECT * FROM rows ORDER BY position")
                let store = SQLiteChatStore(url: url, clock: Clock())
                guard case .unreadable = store.rows(of: scope.assistant) else { return XCTFail(conflict) }
                XCTAssertThrowsError(try store.isUpdate("recent", scope: scope), conflict)
                XCTAssertEqual(try query(db, "SELECT * FROM sqlite_master ORDER BY type,name"), schema)
                XCTAssertEqual(try query(db, "SELECT * FROM update_requests ORDER BY request"), updates)
                XCTAssertEqual(try query(db, "SELECT * FROM rows ORDER BY position"), rows)
            }
        }
    }

    func testIncompleteLayoutAndAmbiguousUpdateObjectsAreNeverInitializedAsEmpty() throws {
        for sql in [
            Self.seven + "DROP TABLE rows;",
            Self.seven + "DROP INDEX rows_incoming;",
            Self.seven + "DROP TABLE duties;",
            Self.seven + "DROP INDEX update_scope;",
            Self.seven + "DROP TABLE update_import; CREATE TABLE update_import (digest TEXT);",
            Self.seven + "DROP TABLE update_requests;",
            Self.six + "CREATE VIEW update_requests AS SELECT assistant FROM chats;",
            Self.six + "CREATE TABLE update_requests (digest TEXT, unexpected INTEGER);",
            "CREATE TABLE assistant_binding (original TEXT);",
            Self.seven + "PRAGMA user_version=5;"
        ] {
            let url = try fixture(sql)
            try withDatabase(url) { db in
                let schema = try query(db, "SELECT * FROM sqlite_master ORDER BY name")
                let layout = try query(db, "PRAGMA user_version")
                let store = SQLiteChatStore(url: url, clock: Clock())
                guard case .unreadable = store.known() else { return XCTFail(sql) }
                XCTAssertThrowsError(try store.assistantJournal(owner))
                XCTAssertEqual(try query(db, "SELECT * FROM sqlite_master ORDER BY name"), schema)
                XCTAssertEqual(try query(db, "PRAGMA user_version"), layout)
            }
        }
    }

    func testCommittedHistoryStillInWALSurvivesUpgradeAndRestart() throws {
        let url = try fixture(Self.seven)
        // Keep this ordinary connection open. No checkpoint or last close
        // between committing the history to the empty WAL and opening the store.
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, "PRAGMA journal_mode"), [["wal"]])
            try execute(db, "PRAGMA wal_autocheckpoint=0; PRAGMA wal_checkpoint(TRUNCATE);")
            XCTAssertEqual(try query(db, "SELECT count(*) FROM rows"), [["0"]])
            try execute(db, "BEGIN IMMEDIATE; \(history) \(receipts) COMMIT;")
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path + "-wal")
            XCTAssertGreaterThan(try XCTUnwrap(attributes[.size] as? NSNumber).int64Value, 32)
            let store = SQLiteChatStore(url: url, clock: Clock())
            try checkHistory(store)
            XCTAssertTrue(try store.isUpdate("replay", scope: scope))
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
            XCTAssertEqual(try query(db, Self.importCount), [["0"]])
            XCTAssertEqual(try query(db, "SELECT * FROM sqlite_sequence"), [["rows","41"]])
        }
        try checkHistory(SQLiteChatStore(url: url, clock: Clock()))
    }

    func testCurrentSchemaStillExpiresSettledReceiptsAndPersistsJournalAndBinding() throws {
        let url = try fixture(Self.seven + history + receipts + Self.operations + Self.binding)
        let identity = try AssistantIdentity(id: "desk", generation: "one", key: LinkPublicKey(hex: scope.assistant))
        try withDatabase(url) { db in
            let schema = try query(db, "PRAGMA schema_version")
            let store = SQLiteChatStore(url: url, clock: Clock())
            store.didCreateAssistantTable = { _ in XCTFail("Current schema should not change") }
            try checkHistory(store)
            XCTAssertEqual(try query(db, Self.expiredCount), [["0"]])
            XCTAssertEqual(try query(db, "PRAGMA schema_version"), schema)
            try store.bindAssistant(identity, computer: LinkPublicKey(hex: computer), device: LinkPublicKey(hex: scope.device))
            var journal = try store.assistantJournal(owner)
            XCTAssertEqual(journal.identity, identity)
            journal.revision = 42
            try store.saveAssistantJournal(journal)
        }
        let reopened = SQLiteChatStore(url: url, clock: Clock())
        XCTAssertEqual(try reopened.assistantJournal(owner).revision, 42)
        XCTAssertEqual(try reopened.assistantJournal(owner).identity, identity)
        try reopened.removeUpdatesAfterUnpairing(device: scope.device)
        // The operations end with the pairing. Whose chat this is stays.
        let ended = try reopened.assistantJournal(owner)
        XCTAssertEqual(ended.revision, 0)
        XCTAssertEqual(ended.identity, identity)
        XCTAssertEqual(ended.computer?.hex, computer)
        try checkHistory(reopened)
    }

    func testKeptChatGoesOnOnlyForTheSameAssistant() throws {
        let url = try fixture(Self.seven + history)
        let assistant = try LinkPublicKey(hex: scope.assistant)
        let desktop = try LinkPublicKey(hex: computer)
        let identity = try AssistantIdentity(id: "desk", generation: "one", key: assistant)
        func device(_ n: UInt8) throws -> LinkPublicKey {
            try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [n]).publicKey
        }
        var store = SQLiteChatStore(url: url, clock: Clock())
        try store.bindAssistant(identity, computer: desktop, device: device(21))
        try store.removeUpdatesAfterUnpairing(device: device(21).hex)
        store = SQLiteChatStore(url: url, clock: Clock())
        let recreated = try AssistantIdentity(id: "desk", generation: "two", key: assistant)
        XCTAssertThrowsError(try store.bindAssistant(identity, computer: device(9), device: device(23)))
        XCTAssertThrowsError(try store.bindAssistant(recreated, computer: desktop, device: device(23)))
        XCTAssertEqual(try store.boundAssistants(device: device(23)), [])
        try store.bindAssistant(identity, computer: desktop, device: device(24))
        XCTAssertEqual(try store.boundAssistants(device: device(24)), [assistant.hex])
        XCTAssertEqual(try store.boundAssistants(device: device(21)), [])
        try checkHistory(store)
    }

    /// In the store of a computer's first assistant: who was connected
    /// since the scan. Each scan starts with nobody.
    func testConnectedAssistantsStayNotedUntilTheNextScan() throws {
        let url = try fixture(Self.seven + history)
        let desktop = try LinkPublicKey(hex: computer)
        func key(_ n: UInt8) throws -> LinkPublicKey {
            try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [n]).publicKey
        }
        let first = try AssistantIdentity(id: "desk", generation: "one", key: key(31))
        let second = try AssistantIdentity(id: "work", generation: "one", key: key(32))
        var store = SQLiteChatStore(url: url, clock: Clock())
        for identity in [first, second, first] {
            try store.bindAssistant(identity, computer: desktop, device: key(21))
        }
        store = SQLiteChatStore(url: url, clock: Clock())
        XCTAssertEqual(try store.boundAssistants(device: key(21)), try [key(31).hex, key(32).hex])
        XCTAssertEqual(try store.boundAssistants(device: key(22)), [])
        try store.bindAssistant(first, computer: desktop, device: key(22))
        XCTAssertEqual(try store.boundAssistants(device: key(22)), try [key(31).hex])
        try checkHistory(store)
    }

    func testEarlierLayoutsStillUpgradeRegistryPurgesAndOutstandingRequests() throws {
        for layout in [2, 3, 4] {
            let base: String
            switch layout {
            case 2: base = Self.rows + "PRAGMA user_version=2;"
            case 3: base = Self.rows + Self.registry + "PRAGMA user_version=3;"
            default: base = Self.six
            }
            let url = try fixture(base + history)
            let store = SQLiteChatStore(url: url, clock: Clock())
            try checkHistory(store)
            guard case .value(let known) = store.known(), case .value(let purges) = store.purges() else {
                return XCTFail("Unreadable registry")
            }
            XCTAssertEqual(known, layout == 2 ? [KnownChat(assistant: scope.assistant, name: "", used: 20)] : [])
            XCTAssertTrue(purges.isEmpty)
            try withDatabase(url) { db in
                XCTAssertEqual(try query(db, "PRAGMA user_version"), [["4"]])
                XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
                XCTAssertEqual(try query(db, Self.importCount), [["1"]])
            }
            var pending = file
            pending.items = [(number: 6, itemID: "queued")]
            pending.updates = [.init(id: "queued", number: 6, at: 20)]
            try store.reconcileUpdates(pending, scope: scope, adding: nil)
            XCTAssertTrue(try store.isUpdate("queued", scope: scope))
        }
    }

    func testDigestOnlyDraftIsRenamedOnceAndImported() throws {
        let url = try fixture(Self.six + history + Self.draft + "INSERT INTO update_requests VALUES ('\(digest("old"))');")
        try checkHistory(SQLiteChatStore(url: url, clock: Clock()))
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, "SELECT * FROM update_import"), [[digest("old")]])
            XCTAssertEqual(try query(db, Self.assistantCount), [["2"]])
        }
        let store = SQLiteChatStore(url: url, clock: Clock())
        try store.reconcileUpdates(file, scope: scope, adding: nil)
        XCTAssertTrue(try store.isUpdate("old", scope: scope))
        try withDatabase(url) { db in
            XCTAssertEqual(try query(db, Self.importCount), [["0"]])
            XCTAssertEqual(try query(db, "SELECT digest,request FROM update_requests"), [[digest("old"),"0"]])
        }
    }

    func testNewLegacyAndAdditionalSlotsStillRequireTheirOwnBinding() throws {
        let legacy = try location()
        let extra = try location()
        let slot = LinkSlot.additional(try LinkPublicKey(hex: scope.assistant))
        let other = LinkSlot.additional(try LinkPublicKey(hex: computer))
        let journal = AssistantJournal(owner: owner)
        XCTAssertEqual(try SQLiteChatStore(url: legacy, clock: Clock()).assistantJournal(owner), journal)
        XCTAssertThrowsError(try SQLiteChatStore(url: legacy, clock: Clock(), slot: slot, preparing: true).recordDevice(scope.device))
        XCTAssertThrowsError(try SQLiteChatStore(url: extra, clock: Clock(), slot: slot).recordDevice(scope.device))
        do {
            let preparing = SQLiteChatStore(url: extra, clock: Clock(), slot: slot, preparing: true)
            try preparing.recordDevice(scope.device)
            XCTAssertEqual(try preparing.assistantJournal(owner), journal)
        }
        XCTAssertThrowsError(try SQLiteChatStore(url: extra, clock: Clock()).assistantJournal(owner))
        XCTAssertThrowsError(try SQLiteChatStore(url: extra, clock: Clock(), slot: other).matchesDevice(scope.device))
        let reopened = SQLiteChatStore(url: extra, clock: Clock(), slot: slot)
        XCTAssertTrue(try reopened.matchesDevice(scope.device))
        XCTAssertFalse(try reopened.matchesDevice(computer))
        XCTAssertEqual(try reopened.assistantJournal(owner), journal)
    }
}
