import BrigliaLink
import XCTest

/// Codex's review of the app's third slice, round 2, in the model: RR1 and
/// RR4 (the names are read-only on the phone), RR3 (unknown activity and
/// unmeasured memory are said as such on every surface) and the phone
/// identity note.
final class SliceThreeRoundTwoModelTests: XCTestCase {
    /// S3R2-M1 (RR1, RR4). With the real link layer, a rename asks nothing of
    /// the link and the names are not offered for editing; the sample data
    /// keeps its own.
    func testLiveStoreNeverRenames() throws {
        let link = MockLink(scenario: .idle)
        let live = AppStore(link: link, isLive: true)
        let before = try XCTUnwrap(live.current?.name)
        XCTAssertTrue(live.isRemote)
        XCTAssertFalse(live.rename(live.target, to: "Renamed"), "a rename was asked with the real link layer")
        XCTAssertEqual(live.current?.name, before, "the name changed with the real link layer")
        XCTAssertFalse(live.namesAreEditable)
        let sample = AppStore(link: MockLink(scenario: .idle))
        XCTAssertTrue(sample.namesAreEditable)
    }

    /// S3R2-M2 (RR3). Activity the computer did not give is not "ready": not
    /// before its first reading, not when the reading does not say.
    func testUnknownActivityIsNotReady() {
        let since = Date(timeIntervalSince1970: 100)
        XCTAssertNotEqual(RemoteMapping.assistantState(online: true, offlineSince: since, status: nil, stateAt: nil), .idle,
                          "before the first reading the assistant is shown as ready")
        var status = RemoteState.Status()
        status.working = nil
        XCTAssertNotEqual(RemoteMapping.assistantState(online: true, offlineSince: since, status: status, stateAt: 5_000), .idle,
                          "a reading that does not say is shown as ready")
        status.working = false
        XCTAssertEqual(RemoteMapping.assistantState(online: true, offlineSince: since, status: status, stateAt: 5_000), .idle)
        status.working = true
        status.steps = ["reading"]
        XCTAssertEqual(RemoteMapping.assistantState(online: true, offlineSince: since, status: status, stateAt: 5_000),
                       .working(step: "reading", since: Date(timeIntervalSince1970: 5)))
        XCTAssertEqual(RemoteMapping.assistantState(online: false, offlineSince: since, status: status, stateAt: 5_000),
                       .offline(since: since))
    }

    /// S3R2-M2b (RR3). Unknown is said as unknown (not run on old code: the
    /// case is new).
    func testUnknownActivityIsSaidUnknown() {
        let since = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(RemoteMapping.assistantState(online: true, offlineSince: since, status: nil, stateAt: nil), .unknown)
        var status = RemoteState.Status()
        status.working = true
        XCTAssertEqual(RemoteMapping.assistantState(online: true, offlineSince: since, status: status, stateAt: nil), .unknown,
                       "working with no reading time is shown as idle or with a made-up time")
    }

    /// S3R2-M3 (RR3). Memory the computer has not measured has no gauge
    /// value, also for accessibility ("0%" before).
    func testUnmeasuredMemoryHasNoNumber() {
        var snapshot = StatusSnapshot()
        snapshot.memoryMeasured = false
        snapshot.memoryUsed = 0
        XCTAssertNil(snapshot.gaugeFraction, "an unmeasured memory has a gauge position")
        XCTAssertFalse(snapshot.memoryAccessibilityValue.contains("%"), "an unmeasured memory says \(snapshot.memoryAccessibilityValue)")
        snapshot.memoryMeasured = true
        snapshot.memoryUsed = 105
        snapshot.memoryLimit = 250
        XCTAssertEqual(snapshot.gaugeFraction ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertEqual(snapshot.memoryAccessibilityValue, "42%")
    }

    /// S3R2-M4 (note). Two phones of the same name paired at the same second
    /// are still two rows.
    func testPhonesOfTheSameNameAndTimeAreTwoRows() {
        var state = RemoteState(id: "x", version: 1)
        state.phones = [RemoteState.Phone(name: "iPhone", pairedAt: 7, thisPhone: false, connected: true),
                        RemoteState.Phone(name: "iPhone", pairedAt: 7, thisPhone: false, connected: true)]
        var report = RemoteDesk.Report()
        report.state = state
        let phones = RemoteMapping.view(report).phones
        XCTAssertEqual(phones.count, 2)
        XCTAssertEqual(Set(phones.map(\.id)).count, 2, "two phones are one row")
    }
}
