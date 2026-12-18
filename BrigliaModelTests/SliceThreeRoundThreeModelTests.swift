import BrigliaLink
import XCTest

/// Codex's review of the app's third slice, round 3, in the
/// model.
final class SliceThreeRoundThreeModelTests: XCTestCase {
    /// S3R3-M1 (R3-2). The real link layer's status when the phone is no
    /// longer paired (a plain unpair with Status open) has no measurement:
    /// no gauge position, no percentage for accessibility.
    func testStatusWithoutAPairingIsNotMeasured() {
        let status = RemoteMapping.liveStatus(paired: false, view: nil, relaysOnline: 0, relaysTotal: 0)
        XCTAssertFalse(status.memoryMeasured, "a status with no pairing says memory was measured")
        XCTAssertNil(status.gaugeFraction)
        XCTAssertFalse(status.memoryAccessibilityValue.contains("%"), "a status with no pairing says \(status.memoryAccessibilityValue)")
        // Paired, before the first reading: not measured either.
        XCTAssertFalse(RemoteMapping.liveStatus(paired: true, view: nil, relaysOnline: 1, relaysTotal: 1).memoryMeasured)
    }
}
