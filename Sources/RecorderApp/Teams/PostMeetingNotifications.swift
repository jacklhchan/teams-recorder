import Combine
import Foundation
import UserNotifications

@MainActor
protocol PostMeetingNoticeClient {
    func requestPermission() async throws -> Bool
    func deliver(_ id: UUID) async throws
    func withdraw(_ ids: [UUID])
}

@MainActor
private struct SystemPostMeetingNoticeClient: PostMeetingNoticeClient {
    func requestPermission() async throws -> Bool {
        guard PostMeetingNotifications.hasNotificationHost else { return false }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
    }

    func deliver(_ id: UUID) async throws {
        guard PostMeetingNotifications.hasNotificationHost else { throw CocoaError(.featureUnsupported) }
        let content = UNMutableNotificationContent()
        content.title = "Teams transcript ready"
        content.body = "Review the transcript and choose whether to prepare a message for Your dot."
        content.categoryIdentifier = PostMeetingNotifications.category
        // Lock-screen notifications contain no meeting titles, transcript or local paths.
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
        )
    }

    func withdraw(_ ids: [UUID]) {
        guard !ids.isEmpty, PostMeetingNotifications.hasNotificationHost else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids.map(\.uuidString))
        center.removeDeliveredNotifications(withIdentifiers: ids.map(\.uuidString))
    }
}

@MainActor
final class PostMeetingNotifications: ObservableObject {
    nonisolated static let category = "recorder.teams.transcript-ready"
    nonisolated static let reviewAction = "recorder.teams.review"
    nonisolated static let laterAction = "recorder.teams.later"
    // The unbundled SwiftPM executable has no Notification Center application identity.
    nonisolated static var hasNotificationHost: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }
    private static let enabledKey = "teamsPostMeetingNotificationsEnabled"
    private static let deliveredKey = "teamsPostMeetingNotifiedIDs"

    @Published private(set) var enabled: Bool
    @Published private(set) var requestingPermission = false
    @Published private(set) var feedback: String?
    @Published private(set) var requestedReviewID: UUID?

    private let defaults: UserDefaults
    private let client: any PostMeetingNoticeClient
    private var readyIDs: Set<UUID> = []
    private var notified: Set<UUID>
    private var permissionGeneration = 0
    private var delivery: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, client: (any PostMeetingNoticeClient)? = nil) {
        self.defaults = defaults
        self.client = client ?? SystemPostMeetingNoticeClient()
        enabled = defaults.bool(forKey: Self.enabledKey)
        notified = Set((defaults.stringArray(forKey: Self.deliveredKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    func setEnabled(_ value: Bool) async {
        permissionGeneration += 1
        let generation = permissionGeneration
        feedback = nil
        guard value else {
            enabled = false
            requestingPermission = false
            defaults.set(false, forKey: Self.enabledKey)
            client.withdraw(Array(readyIDs))
            return
        }
        requestingPermission = true
        let granted = (try? await client.requestPermission()) == true
        guard generation == permissionGeneration else { return }
        requestingPermission = false
        enabled = granted
        defaults.set(granted, forKey: Self.enabledKey)
        if granted { scheduleDelivery() }
        else { feedback = "Notifications are off. You can still review meetings in Recorder. To allow alerts, open macOS System Settings → Notifications." }
    }

    func updateReadyIDs(_ ids: Set<UUID>) {
        let removed = readyIDs.subtracting(ids)
        readyIDs = ids
        if !removed.isEmpty { client.withdraw(Array(removed)) }
        scheduleDelivery()
    }

    private func scheduleDelivery() {
        guard enabled, delivery == nil, !readyIDs.isSubset(of: notified) else { return }
        delivery = Task { [weak self] in
            guard let self else { return }
            var attempted = Set<UUID>()
            while enabled, let id = readyIDs.subtracting(notified).subtracting(attempted).first {
                attempted.insert(id)
                do {
                    try await client.deliver(id)
                    guard enabled, readyIDs.contains(id) else {
                        client.withdraw([id])
                        continue
                    }
                    notified.insert(id)
                    defaults.set(notified.map(\.uuidString), forKey: Self.deliveredKey)
                } catch {
                    feedback = "macOS could not display the alert. The meeting is available to review in Recorder."
                }
            }
            delivery = nil
        }
    }

    func waitForDelivery() async { await delivery?.value }

    nonisolated static func reviewID(category: String, request: String, action: String) -> UUID? {
        guard category == Self.category,
              action == Self.reviewAction || action == UNNotificationDefaultActionIdentifier else { return nil }
        return UUID(uuidString: request)
    }

    func requestReview(_ id: UUID) { requestedReviewID = id }
    func consumeReview(_ id: UUID) {
        if requestedReviewID == id { requestedReviewID = nil }
    }
}
