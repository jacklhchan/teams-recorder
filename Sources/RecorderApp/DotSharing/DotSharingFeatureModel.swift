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

struct DotShareSubmissionOutcome {
    let accepted: Bool
    let message: String
}

@MainActor
final class DotSharingFeatureModel: ObservableObject {
    @Published private(set) var receipts: [DotShareReceipt] = []
    @Published private(set) var status = "Review the transcript, copy the complete message, then paste it into Your dot and press Send."
    let store: DotShareOutbox
    let privacyPolicy: PrivacyModePolicy
    private var active = false
    private let manualSharingClient: DotManualSharingClient

    init(store: DotShareOutbox, privacyPolicy: PrivacyModePolicy,
         manualSharingClient: DotManualSharingClient? = nil) {
        self.store = store
        self.privacyPolicy = privacyPolicy
        self.manualSharingClient = manualSharingClient ?? .live
    }

    func prepareManualSend(_ request: DotShareRequest) -> DotShareSubmissionOutcome {
        guard privacyPolicy.admitThirdPartyProcessing() == .allowed else {
            return .init(accepted: false, message: PrivacyModePolicy.localOnlyMessage)
        }
        do { try request.validate() }
        catch { return .init(accepted: false, message: error.localizedDescription) }
        guard manualSharingClient.copyText(request.manualMessage) else {
            return .init(accepted: false, message: "Could not copy the message. Try again.")
        }
        let opened = manualSharingClient.openURL(URL(string: "https://chatgpt.com/dots/home")!)
        status = opened
            ? "Copied the complete message. Paste it into Your dot and press Send."
            : "Copied the complete message. Open Your dot, paste it and press Send."
        return .init(accepted: true, message: status)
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

    func submit(_ request: DotShareRequest) async -> DotShareSubmissionOutcome {
        guard privacyPolicy.admitThirdPartyProcessing() == .allowed else {
            return .init(accepted: false, message: PrivacyModePolicy.localOnlyMessage)
        }
        active = true
        do {
            try store.setSharingAllowed(true)
            let store = store
            let receipt = try await Task.detached(priority: .utility) { try store.enqueue(request) }.value
            status = privacyPolicy.isEnabled ? "Queued locally. Privacy Mode pauses sharing." : receipt.message
            await refresh()
            return .init(accepted: true, message: status)
        } catch {
            status = error.localizedDescription
            return .init(accepted: false, message: status)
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
