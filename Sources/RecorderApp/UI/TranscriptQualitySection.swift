import SwiftUI

struct TranscriptQualitySection: View {
    let report: TranscriptQualityReport
    let isCurrent: Bool
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Transcript quality", systemImage: "text.badge.checkmark")
                .font(.headline)
            Text(statusText).font(.callout).foregroundStyle(.secondary)
            Text(confidenceText).font(.callout)
            if report.warningCount == 0 {
                Text("No suspicious patterns detected. This does not verify transcription accuracy.")
                    .font(.callout)
            } else {
                DisclosureGroup("\(report.warningCount) quality warnings — review against the recording", isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Chunk \(row.chunk): \(Self.timestamp(row.warning.start))–\(Self.timestamp(row.warning.end)) · \(row.warning.reason.label)")
                                    .font(.callout.weight(.medium))
                                Text(row.warning.excerpt).font(.callout).textSelection(.enabled)
                            }
                            .background(RecorderDestinationAccessibilityMarker(
                                identifier: "recorder.transcript.quality.warning",
                                label: "\(Self.timestamp(row.warning.start))–\(Self.timestamp(row.warning.end)) · \(row.warning.reason.label) · \(row.warning.excerpt)"
                            ))
                        }
                        if report.warningCount > 100 {
                            Text("Showing the first 100 warnings. The full report is saved in transcription.json in the recording folder.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("recorder.transcript.quality")
        .background(RecorderDestinationAccessibilityMarker(
            identifier: "recorder.transcript.quality",
            label: "Transcript quality. " + statusText + " " + confidenceText
        ))
    }

    private var statusText: String {
        isCurrent
            ? "Advisory checks only. Transcript text has not been removed or rewritten by these checks."
            : "This report refers to the original transcription. The current text has changed; warnings may no longer apply."
    }

    private var confidenceText: String {
        report.confidenceSegmentCount == 0
            ? "Provider confidence data unavailable. Only repeated text was checked."
            : "Confidence data available for \(report.confidenceSegmentCount) segments. Other segments have text checks only."
    }

    private var rows: [(chunk: Int, warning: TranscriptQualityWarning)] {
        var result: [(Int, TranscriptQualityWarning)] = []
        for chunk in report.chunks {
            for warning in chunk.warnings {
                result.append((chunk.chunkIndex, warning))
                if result.count == 100 { return result }
            }
        }
        return result
    }

    private static func timestamp(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < Double(Int.max) else { return "?" }
        let seconds = Int(value)
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}
