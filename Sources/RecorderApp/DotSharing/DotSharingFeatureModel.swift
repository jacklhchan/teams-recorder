import AppKit
import Combine
import Foundation

@MainActor
struct DotManualSharingClient {
    var copyText: (String) -> Bool
    var openURL: (URL) -> Bool

    static let live = Self(copyText: { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }, openURL: { NSWorkspace.shared.open($0) })
}

enum DotHandoffRoute: Equatable, Sendable {
    case manualCopy, pluginOutbox
}

struct DotShareSubmissionOutcome {
    let message: String
    let requestID: String?
    let route: DotHandoffRoute?
    var accepted: Bool { route != nil }

    fileprivate init(_ message: String, requestID: String? = nil, route: DotHandoffRoute? = nil) {
        self.message = message
        self.requestID = requestID
        self.route = route
    }
}

@MainActor
final class DotSharingFeatureModel: ObservableObject {
    @Published private(set) var receipts: [DotShareReceipt] = []
    @Published private(set) var status = "Review the transcript, copy the complete message, then paste it into Your dot and press Send."
    let store: DotShareOutbox
    let privacyPolicy: PrivacyModePolicy
    // Enabled locally only after the user configures a Dot retrieval task.
    let pluginHandoffAvailable: Bool
    let astraOnly: Bool
    static let astraOnlyMessage = "Dot 只收 Astra High 原版會後稿。Live 字幕、會議筆記同改過嘅稿都唔會送出。"
    private var active = false
    private let manualSharingClient: DotManualSharingClient

    init(store: DotShareOutbox, privacyPolicy: PrivacyModePolicy,
         manualSharingClient: DotManualSharingClient? = nil, pluginHandoffAvailable: Bool = false,
         astraOnly: Bool = false) {
        self.astraOnly = astraOnly
        self.pluginHandoffAvailable = pluginHandoffAvailable
        if pluginHandoffAvailable { status = "直接交稿已啟用。排隊後由 Dot 自動讀取，唔使複製貼上。" }
        self.store = store
        self.privacyPolicy = privacyPolicy
        self.manualSharingClient = manualSharingClient ?? .live
    }

    /// Call after the user confirms this exact meeting, task, and transcript snapshot.
    func handoffConfirmed(_ request: DotShareRequest, sourceFolder: URL? = nil, webinar: Bool = false) async -> DotShareSubmissionOutcome {
        guard pluginHandoffAvailable else { return prepareManualSend(request, sourceFolder: sourceFolder, webinar: webinar) }
        guard allows(request, in: sourceFolder, webinar: webinar) else { return .init(Self.astraOnlyMessage) }
        return await enqueueConfirmed(request)
    }

    private func allows(_ request: DotShareRequest, in folder: URL?, webinar: Bool) -> Bool {
        guard let folder else { return !astraOnly && !webinar }
        guard webinar || astraOnly || RecordingSessionMetadataStoreAdapter().load(in: folder).source == .webinar else { return true }
        guard let original = try? TeamsPostMeetingTranscriptSource.originalAstra(in: folder)
        else { return false }
        return request.transcript.utf8.elementsEqual(original.text.utf8)
    }

    func prepareManualSend(_ request: DotShareRequest, sourceFolder: URL? = nil, webinar: Bool = false) -> DotShareSubmissionOutcome {
        guard allows(request, in: sourceFolder, webinar: webinar) else { return .init(Self.astraOnlyMessage) }
        guard privacyPolicy.admitThirdPartyProcessing() == .allowed else {
            return .init(PrivacyModePolicy.localOnlyMessage)
        }
        do { try request.validate() }
        catch { return .init(error.localizedDescription) }
        guard manualSharingClient.copyText(request.manualMessage) else {
            return .init("Could not copy the message. Try again.")
        }
        let opened = manualSharingClient.openURL(URL(string: "https://chatgpt.com/dots/home")!)
        status = opened
            ? "Copied the complete message. Paste it into Your dot and press Send."
            : "Copied the complete message. Open Your dot, paste it and press Send."
        return .init(status, requestID: request.id, route: .manualCopy)
    }

    func start() {
        active = true
        synchronizePrivacyMode()
    }

    func synchronizePrivacyMode(enabled: Bool? = nil) {
        guard active else { return }
        do { try store.setSharingAllowed(!(enabled ?? privacyPolicy.isEnabled)) }
        catch { status = error.localizedDescription }
    }

    private func enqueueConfirmed(_ request: DotShareRequest) async -> DotShareSubmissionOutcome {
        guard privacyPolicy.admitThirdPartyProcessing() == .allowed else {
            return .init(PrivacyModePolicy.localOnlyMessage)
        }
        active = true
        do {
            try store.setSharingAllowed(true)
            let store = store
            let receipt = try await Task.detached(priority: .utility) { try store.enqueue(request) }.value
            status = privacyPolicy.isEnabled ? "Queued locally. Privacy Mode pauses sharing." : "已排隊，等候 Dot 讀取。唔使複製貼上。"
            await refresh()
            return .init(status, requestID: receipt.id, route: .pluginOutbox)
        } catch {
            status = error.localizedDescription
            return .init(status)
        }
    }

    func refresh() async {
        let store = store
        do { receipts = try await Task.detached(priority: .utility) { try store.receipts() }.value }
        catch { status = error.localizedDescription }
    }

    func retry(_ receipt: DotShareReceipt) async {
        guard privacyPolicy.admitThirdPartyProcessing() == .allowed else {
            status = PrivacyModePolicy.localOnlyMessage
            return
        }
        do {
            let store = store
            try await Task.detached(priority: .utility) { try store.requestRetry(id: receipt.id) }.value
            status = "Retry requested. The confirmed snapshot and request ID are unchanged."
            await refresh()
        } catch { status = error.localizedDescription }
    }
}
