import BrigliaLink
import Foundation
import XCTest

@MainActor
private final class InstallationLab {
    typealias Router = AssistantLinkRouter
    let owner = RouterInstallation()
    let scanner = ScannerConsent()
    let main: AIChoiceLink
    let extra: AIChoiceLink
    var second: LinkSlot { .additional(extra.key) }
    var slots: [LinkSlot] { [.legacy, second] }
    var factories = 0
    var listings = 0
    var opens: [LinkSlot] = []
    var reports: [LinkSlot] = []
    var active: [LinkSlot: Router.Target] = [:]
    var failListing = false
    var failOpen: LinkSlot?
    var onFactory: () -> Void = {}
    var onList: () -> Void = {}
    var onOpen: (LinkSlot) -> Void = { _ in }

    init() throws {
        main = try AIChoiceLink()
        extra = try AIChoiceLink(extra: true)
    }

    func factory(_ gate: ScannerConsent) -> Router.Factory {
        factories += 1
        onFactory()
        XCTAssertTrue(gate === scanner)
        return .init(slots: { [unowned self] in
            listings += 1
            onList()
            if failListing { throw LinkSlotFactory.Failure.unavailable }
            return slots
        }, open: { [unowned self] slot in
            XCTAssertTrue(gate === scanner)
            opens.append(slot)
            onOpen(slot)
            guard slot != failOpen else { throw LinkSlotFactory.Failure.unavailable }
            guard slots.contains(slot) else { throw LinkSlotFactory.Failure.unknownSlot }
            return .init(link: slot == .legacy ? main : extra, activeOwner: { [unowned self] target in
                reports.append(slot)
                active[slot] = target
            })
        }, association: { _ in XCTFail("Association during startup"); return nil },
        reserve: { _ in XCTFail("Reservation during startup"); return .legacy },
        enrollmentAssociation: { _ in XCTFail("Enrollment during startup"); return nil })
    }

    func sync() -> Router {
        owner.synchronous(consent: scanner.consume, scanner: scanner, factory: factory)
    }

    func assertSyncRefused() {
        let before = factories
        let refused = sync()
        XCTAssertTrue(refused.installationRefused)
        XCTAssertFalse(refused === owner.installed)
        XCTAssertNotNil(refused.notice)
        owner.connectPushService(refused)
        owner.startAutomaticEnrollment(refused) { _, _ in XCTFail("Refused enrollment"); return {} }
        refused.recover()
        refused.foreground()
        XCTAssertFalse(refused.stateKnown)
        XCTAssertTrue(refused.assistants.isEmpty)
        XCTAssertEqual(factories, before)
    }
}

final class RouterInstallationTests: XCTestCase {
    @MainActor
    func testSynchronousSceneKeepsLegacyOnListingFailureAndRetriesOnlyMissingHosts() throws {
        let lab = try InstallationLab()
        lab.failListing = true
        let router = lab.sync()
        XCTAssertFalse(router.installationRefused)
        XCTAssertTrue(router === lab.owner.installed)
        XCTAssertFalse(router.stateKnown)
        XCTAssertNotNil(router.notice)
        XCTAssertEqual(lab.opens, [.legacy])
        XCTAssertTrue(lab.sync() === router)
        XCTAssertEqual(lab.listings, 1)
        XCTAssertTrue(lab.reports.isEmpty)
        lab.owner.connectPushService(router)
        XCTAssertTrue(lab.active.isEmpty)
        lab.failListing = false
        router.foreground()
        XCTAssertTrue(router.stateKnown)
        XCTAssertEqual(lab.opens, lab.slots)
        XCTAssertEqual(lab.listings, 2)
        XCTAssertEqual(lab.factories, 1)
        XCTAssertEqual(lab.active[.legacy]?.assistant, lab.main.id)
        XCTAssertEqual(lab.active[lab.second]?.assistant, lab.extra.id)
    }

    @MainActor
    func testSynchronousReentryCannotPublishOrStartObserversDuringListingOrOpen() throws {
        let lab = try InstallationLab()
        var refusals = 0
        lab.onList = { [unowned lab] in
            refusals += 1
            XCTAssertNil(lab.owner.installed)
            lab.assertSyncRefused()
        }
        lab.onOpen = { [unowned lab] _ in lab.onList() }
        let router = lab.sync()
        XCTAssertEqual(refusals, 3)
        XCTAssertEqual(lab.opens, lab.slots)
        XCTAssertTrue(lab.reports.isEmpty)
        XCTAssertTrue(lab.owner.installed === router)
        XCTAssertTrue(lab.sync() === router)
        XCTAssertEqual(lab.factories, 1)
    }
}
