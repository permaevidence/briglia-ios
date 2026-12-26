import BrigliaLink
import XCTest

/// A chat whose assistant was deleted stays under the name and with the
/// picture the person saw last.
final class KeptFacesTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "faces-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    private var kept: Set<String> { Set((defaults.dictionary(forKey: KeptFaces.key) ?? [:]).keys) }

    /// A computer's first assistant and another one, and the app over them.
    @MainActor
    private final class Phone {
        let main: AIChoiceLink
        let other: AIChoiceLink
        let store: AppStore

        init(_ memory: UserDefaults, deleted: Bool = false) throws {
            let first = try AIChoiceLink(), second = try AIChoiceLink(extra: true)
            if deleted { second.state = .disconnected }
            main = first
            other = second
            let factory = AssistantLinkRouter.Factory(slots: { [.legacy, .additional(second.key)] },
                open: { slot in .init(link: slot == .legacy ? first : second) },
                association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
            store = AppStore(link: AssistantLinkRouter(factory: factory), isLive: true, memory: memory)
        }

        /// The computer's list. Without a name: the other one isn't in it.
        func list(_ name: String?, _ character: AssistantCharacter = .ginger, revision: Int64) throws {
            var entries = [try ComputerDirectory.Entry(identity: main.identity, character: .bree, name: "Bree", state: .free)]
            if let name {
                let identity = try AssistantIdentity(id: "work", generation: "second", key: other.key)
                entries.append(try .init(identity: identity, character: character, name: name, state: .free))
            }
            main.operations.directory = try ComputerDirectory(computer: main.key, revision: revision, name: "Station",
                                                              reason: nil, entries: entries)
            main.onChange?()
        }

        /// How the list on the phone shows the other one's kept chat.
        var row: AssistantPanel.Row? {
            store.assistantPanel.sections.first { $0.id == .disconnected }?.rows.first { $0.target?.assistant == other.id }
        }

        /// The other one, wherever the list on the phone has it.
        var shown: AssistantPanel.Row? {
            store.assistantPanel.sections.flatMap(\.rows).first { $0.target?.assistant == other.id }
        }
    }

    @MainActor
    func testADeletedAssistantsChatKeepsTheNameAndPictureSeenLast() throws {
        let phone = try Phone(defaults)
        try phone.list("Notes", revision: 1)
        try phone.list("Office", .hugo, revision: 2)
        XCTAssertNil(phone.row)
        try phone.list(nil, revision: 3)
        phone.other.state = .disconnected
        phone.other.onChange?()
        XCTAssertEqual(phone.row?.name, "Office")
        XCTAssertEqual(phone.row?.portrait, .hugo)

        // Also after the app was closed, when no list has the name any more.
        let again = try Phone(defaults, deleted: true)
        try again.list(nil, revision: 3)
        XCTAssertEqual(again.row?.name, "Office")
        XCTAssertEqual(again.row?.portrait, .hugo)
    }

    /// Just after a deletion the chat is still connected, but the list no
    /// longer has its assistant. Its picture stays, its name is its own.
    @MainActor
    func testAConnectedChatThatNoListHasKeepsItsPicture() throws {
        let phone = try Phone(defaults)
        try phone.list("Notes", .hugo, revision: 1)
        XCTAssertEqual(phone.shown?.portrait, .hugo)
        try phone.list(nil, revision: 2)
        XCTAssertNil(phone.row, "it is still connected")
        XCTAssertEqual(phone.shown?.portrait, .hugo)
        XCTAssertEqual(phone.shown?.name, "Same")

        // Back in the list: what the list says, at once.
        try phone.list("Office", .tofu, revision: 3)
        XCTAssertEqual(phone.shown?.portrait, .tofu)
        XCTAssertEqual(phone.shown?.name, "Office")
        XCTAssertNil(phone.store.assistants.first { $0.id == phone.other.id }?.portrait)
    }

    /// An older Briglia sends no list. Nothing is taken from earlier then,
    /// and an assistant that never was in a list has no picture.
    @MainActor
    func testWithoutAListAConnectedChatLooksAsBefore() throws {
        let phone = try Phone(defaults)
        try phone.list(nil, revision: 1)
        XCTAssertNotNil(phone.shown)
        XCTAssertNil(phone.shown?.portrait)

        try phone.list("Notes", .hugo, revision: 2)
        phone.main.operations.directory = nil
        phone.main.onChange?()
        XCTAssertTrue(phone.store.pairedComputers.isEmpty)
        XCTAssertNotNil(phone.shown)
        XCTAssertNil(phone.shown?.portrait)
        XCTAssertEqual(phone.shown?.name, "Same")
    }

    @MainActor
    func testAChatThatCannotBeReadKeepsItsName() throws {
        let phone = try Phone(defaults)
        try phone.list("Notes", revision: 1)
        phone.other.stateKnown = false
        phone.main.operations.directory = nil
        phone.other.onChange?()
        phone.main.onChange?()
        XCTAssertFalse(phone.store.stateKnown)
        XCTAssertEqual(kept, [phone.main.id, phone.other.id])

        let again = try Phone(defaults, deleted: true)
        again.other.onChange?()
        XCTAssertEqual(again.row?.name, "Notes")
        XCTAssertEqual(again.row?.portrait, .ginger)
    }

    @MainActor
    func testAnErasedChatTakesItsNameWithIt() throws {
        let phone = try Phone(defaults)
        try phone.list("Notes", revision: 1)
        try phone.list(nil, revision: 2)
        phone.other.state = .disconnected
        phone.other.onChange?()
        XCTAssertEqual(kept, [phone.main.id, phone.other.id])
        phone.other.erased = true
        phone.other.onChange?()
        XCTAssertEqual(kept, [phone.main.id])

        // A later moment in which not everything can be read brings nothing back.
        phone.main.stateKnown = false
        phone.main.onChange?()
        XCTAssertEqual(kept, [phone.main.id])
    }

    /// A chat from before the app kept this: its own name, and no picture.
    @MainActor
    func testAnOlderKeptChatHasNoPicture() throws {
        let phone = try Phone(defaults, deleted: true)
        phone.other.onChange?()
        XCTAssertEqual(phone.row?.name, "Same")
        XCTAssertNotNil(phone.row)
        XCTAssertNil(phone.row?.portrait)
    }
}
