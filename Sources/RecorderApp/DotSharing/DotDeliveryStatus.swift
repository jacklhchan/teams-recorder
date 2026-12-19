import Foundation

/// A webhook carries only metadata. Serving the final page on stdio is also
/// distinct from the requesting client acknowledging the complete transcript.
struct DotDeliveryStatus: Sendable {
    let message: String
    let servedAt: Date?
    let lastSuccess: Date?
    let canRetry: Bool
    let withdrawn: Bool

    struct Readback: Decodable {
        let id: String
        let served_at: Double?
        let confirmed_at: Double?
    }

    init(receipt: DotShareReceipt, readback: Readback?, withdrawn: Bool) throws {
        self.withdrawn = withdrawn
        guard readback == nil || readback?.id == receipt.id,
              readback?.confirmed_at == nil || readback?.served_at != nil else {
            throw DotSharingError.unsafeOutbox
        }
        servedAt = readback?.served_at.map { Date(timeIntervalSince1970: $0) }
        lastSuccess = readback?.confirmed_at.map { Date(timeIntervalSince1970: $0) }
        canRetry = !withdrawn && lastSuccess == nil && receipt.canRetry
        if withdrawn {
            message = lastSuccess == nil ? "已停止自動交稿" : "先前已收妥全文，已停止分享"
            return
        }
        if lastSuccess != nil {
            message = "已確認收妥全文"
            return
        }
        let progress = servedAt != nil ? "已提供全文，等候收妥確認" :
            (readback != nil ? "已提供部分逐字稿" : "等候讀取全文")
        switch receipt.state {
        case .waitingForConnection:
            message = progress
        case .delivered:
            message = "已送出通知，" + progress
        case .queued:
            message = "通知會自動重試，" + progress
        case .failed:
            message = (receipt.canRetry ? "通知傳送失敗，可重試" : "通知被拒，請重新連接 Your dot") + "。" + progress
        }
    }
}
