import BrigliaLink
import XCTest

/// Codex's review of the app's third slice, round 2, in the link layer: RR1
/// and RR4, decided by the owner (2026-11-26): the assistant's name and
/// "Your name" are read-only on the phone; no `/assistantname` or `/setname`
/// line can leave the app (the CLI's pending proposal is shared by every
/// channel, and its `confirm` names no proposal).
final class SliceThreeRoundTwoTests: XCTestCase {
    /// S3R2-1 (RR1, RR4). The last gate of every command line refuses the
    /// computer's name commands, their Italian alias and their confirmation,
    /// whatever their case and spacing; every other command line passes.
    func testNoNameLineCanLeaveTheApp() {
        let refused = [
            "/assistantname Bree Lab", "/assistantname confirm", "/assistantname", "/nomeassistente Bree", "/setname Alex",
            "/setname confirm", "/setname", "  /SetName  Alex", "/ASSISTANTNAME x", "\t/NomeAssistente x", "/setname\tAlex",
        ]
        for line in refused { XCTAssertNil(PhoneCommand.allowed(line), "\(line) could leave the app") }
        let passed = ["/prune", "/restart", "/upgrade status", "/spend", "/more5", "/keepsummaries 10", "/unpair iPhone",
                      "/setnamex", "/assistantnames"]
        for line in passed { XCTAssertEqual(PhoneCommand.allowed(line), line, "\(line) is refused") }
    }
}
