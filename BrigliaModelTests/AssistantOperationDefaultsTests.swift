import BrigliaLink
import XCTest

final class AssistantOperationDefaultsTests: XCTestCase {
    @MainActor
    func testSampleAndUnroutedLinksHaveNoAuthorityEvenWithAnExternalReading() async throws {
        let sample: AssistantLink = MockLink(scenario: .idle)
        let id = try XCTUnwrap(sample.assistants.first?.id)
        XCTAssertNil(sample.assistantOperations(for: id))

        let scope = ChatScope(assistant: id, device: "device", wipe: 0)
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: 1)))
        desk.refresh()
        let access = try XCTUnwrap(desk.report.access)
        let target = try AssistantIdentity(id: "work", generation: "one", key: nil)
        let unavailable = await sample.assistantIntent(.refresh, using: access)
        let enrolled = await sample.enrollAssistant(target, using: access)
        XCTAssertFalse(unavailable)
        XCTAssertFalse(enrolled)

        let factory = AssistantLinkRouter.Factory(slots: { [.legacy] }, open: { _ in .init(link: sample) },
            association: { _ in XCTFail("unexpected association"); return nil },
            reserve: { _ in XCTFail("unexpected reservation"); return .legacy })
        let router = AssistantLinkRouter(factory: factory)
        XCTAssertNil(router.assistantOperations(for: id))
        let submitted = await router.assistantIntent(.retry(operationID: "external"), using: access)
        let paired = await router.enrollAssistant(target, using: access)
        XCTAssertFalse(submitted)
        XCTAssertFalse(paired)
    }
}
