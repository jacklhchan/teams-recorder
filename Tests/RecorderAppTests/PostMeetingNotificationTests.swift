import XCTest
@testable import RecorderApp

@MainActor
final class PostMeetingNotificationTests: XCTestCase {
    func testDefaultDoesNotRequestPermissionOrDeliverAndDeniedLeavesInAppReviewAvailable() async throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let client = PostMeetingNoticeSpy()
        let notices = PostMeetingNotifications(defaults: store, client: client)
        notices.updateReadyIDs([UUID()])
        await notices.waitForDelivery()
        XCTAssertFalse(notices.enabled)
        XCTAssertEqual(client.requests, 0)
        XCTAssertTrue(client.delivered.isEmpty)
        await notices.setEnabled(true)
        XCTAssertEqual(client.requests, 1)
        XCTAssertFalse(notices.enabled)
        XCTAssertNotNil(notices.feedback)
    }

    func testOptInDeliversOnceAcrossRendersAndRelaunchAndRetiresRemovedJobs() async throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let client = PostMeetingNoticeSpy()
        client.allowed = true
        let id = UUID()
        let notices = PostMeetingNotifications(defaults: store, client: client)
        notices.updateReadyIDs([id])
        await notices.setEnabled(true)
        notices.updateReadyIDs([id])
        await notices.waitForDelivery()
        XCTAssertEqual(client.delivered, [id])
        let relaunched = PostMeetingNotifications(defaults: store, client: client)
        relaunched.updateReadyIDs([id])
        await relaunched.waitForDelivery()
        XCTAssertEqual(client.delivered, [id])
        relaunched.updateReadyIDs([])
        XCTAssertTrue(client.withdrawn.contains(id))
    }

    func testNotificationReviewRoutesOnlyKnownCategoryAndOpaqueMeetingID() {
        let id = UUID()
        XCTAssertEqual(PostMeetingNotifications.reviewID(category: PostMeetingNotifications.category,
                           request: id.uuidString, action: PostMeetingNotifications.reviewAction), id)
        XCTAssertNil(PostMeetingNotifications.reviewID(category: "other", request: id.uuidString,
                                                       action: PostMeetingNotifications.reviewAction))
        XCTAssertNil(PostMeetingNotifications.reviewID(category: PostMeetingNotifications.category,
                                                       request: "stale-path", action: PostMeetingNotifications.reviewAction))
        XCTAssertNil(PostMeetingNotifications.reviewID(category: PostMeetingNotifications.category,
                                                       request: id.uuidString, action: PostMeetingNotifications.laterAction))
    }
}

@MainActor
private final class PostMeetingNoticeSpy: PostMeetingNoticeClient {
    var allowed = false
    var requests = 0
    var delivered: [UUID] = []
    var withdrawn: [UUID] = []
    func requestPermission() async throws -> Bool { requests += 1; return allowed }
    func deliver(_ id: UUID) async throws { delivered.append(id) }
    func withdraw(_ ids: [UUID]) { withdrawn += ids }
}
