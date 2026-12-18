import BrigliaLink
import XCTest

/// (Media slice) what a viewer, Quick
/// Look and the share sheet open is a named copy of the vault's file, and no
/// copy outlives an erase of the vault.
final class MediaNamedCopiesTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        NamedCopies.sweep()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("named-copies-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        NamedCopies.sweep()
        try? FileManager.default.removeItem(at: root)
    }

    /// NC3. Deleting the chat (an erase of the vault) removes every named
    /// copy: none of its files is readable after it, on the disk vault and
    /// on the memory one.
    func testEraseOfTheVaultRemovesTheNamedCopies() throws {
        let vault = DiskFileVault(directory: root)
        let scope = ChatScope(assistant: "ab12", device: "cd34", wipe: 1)
        try vault.keep(Array("a picture".utf8), scope: scope, id: "row-1")
        let kept = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        XCTAssertEqual(kept.pathExtension, "", "the vault's own naming changed (this slice keeps it)")
        let copy = try NamedCopies.make(from: kept, name: "IMG_0001.jpg", mime: "image/jpeg")
        XCTAssertEqual(copy.lastPathComponent, "IMG_0001.jpg")
        XCTAssertEqual(try Data(contentsOf: copy), Data("a picture".utf8))
        try vault.erase(assistant: "ab12", before: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "a named copy is readable after its chat was erased")
        XCTAssertEqual(NamedCopies.count(), 0)

        let memory = MemoryFileVault()
        try memory.keep(Array("b".utf8), scope: scope, id: "row-2")
        let other = try NamedCopies.make(from: try XCTUnwrap(memory.url(scope: scope, id: "row-2")), name: "notes", mime: "text/plain")
        try memory.erase(assistant: "ab12", before: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path), "a named copy outlived an erase of the memory vault")
    }
}
