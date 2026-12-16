import SwiftUI

struct RecoveryCenterView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.recorderReduceMotionOverride) private var reduceMotionOverride

    private var snapshot: RecoveryCenterSnapshot { model.recoveryCenterSnapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Recovery")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .background(
                    RecorderDestinationAccessibilityMarker(
                        identifier: "recorder.recovery.title",
                        label: "Recovery"
                    )
                )

            if snapshot.items.isEmpty {
                ContentUnavailableView(
                    "No local recordings need recovery",
                    systemImage: "checkmark.circle"
                )
            } else {
                retainedCopies
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(RecoveryCenterGroup.allCases, id: \.self) { group in
                            let items = snapshot.items.filter { group.contains($0) }
                            if !items.isEmpty {
                                itemGroup(group, items: items)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }

            actions
        }
        .padding(20)
        .animation((reduceMotionOverride ?? reduceMotion) ? nil : .easeOut(duration: 0.18), value: snapshot.items.isEmpty)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier(RecorderActionID.recoveryCenterRoot)
        .background(
            RecorderDestinationAccessibilityMarker(
                identifier: "recorder.destination.recovery"
            )
        )
        .background(
            RecorderDestinationAccessibilityMarker(
                identifier: RecorderActionID.recoveryCenterRoot
            )
        )
    }

    @ViewBuilder
    private var retainedCopies: some View {
        if snapshot.presentation.retainedLocalCount > 0 {
            Label(
                "\(snapshot.presentation.retainedLocalCount) recordings retained locally",
                systemImage: "externaldrive.badge.exclamationmark"
            )
            .accessibilityIdentifier(RecorderActionID.recoveryCenterRetainedCount)
            .background(
                RecorderDestinationAccessibilityMarker(
                    identifier: RecorderActionID.recoveryCenterRetainedCount,
                    label: "\(snapshot.presentation.retainedLocalCount) recordings retained locally"
                )
            )
        }
    }

    private func itemGroup(
        _ group: RecoveryCenterGroup,
        items: [RecoveryCenterItem]
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id { Divider() }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(sourceLabel(for: item.source)).font(.headline)
                            Text(item.safeStatusText)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Text(item.createdAt, format: .dateTime.year().month().day().hour().minute())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(
                        group == .needsAttention
                            ? RecorderActionID.recoveryCenterNeedsAttention
                            : "recorder.recovery.item.\(item.id.uuidString)"
                    )
                    .background(
                        RecorderDestinationAccessibilityMarker(
                            identifier: group == .needsAttention
                                ? RecorderActionID.recoveryCenterNeedsAttention
                                : "recorder.recovery.item.\(item.id.uuidString)",
                            label: "\(sourceLabel(for: item.source)) \(group.stateLabel) \(item.safeStatusText)"
                        )
                    )
                }
            }
        } label: {
            Label(group.title, systemImage: group.symbol)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .background(
                    RecorderDestinationAccessibilityMarker(
                        identifier: "recorder.recovery.group.\(group.identifier)",
                        label: group.title
                    )
                )
        }
    }

    @ViewBuilder
    private var actions: some View {
        HStack {
            if snapshot.items.contains(where: \.canRetry) {
                Button("Retry Now", systemImage: "arrow.clockwise", action: model.retryPendingRecordings)
                    .accessibilityIdentifier(RecorderActionID.recoveryCenterRetry)
                    .background(
                        RecorderDestinationAccessibilityMarker(
                            identifier: RecorderActionID.recoveryCenterRetry
                        )
                    )
            }
            if snapshot.presentation.retainedLocalCount > 0 {
                Button("Open Local Copies", systemImage: "folder", action: model.openPendingRecordingsFolder)
                    .accessibilityIdentifier(RecorderActionID.recoveryCenterOpenLocal)
                    .background(
                        RecorderDestinationAccessibilityMarker(
                            identifier: RecorderActionID.recoveryCenterOpenLocal
                        )
                    )
            }
            if model.recordingDestinationState == .needsFolderAccess {
                Button("Restore Folder Access", systemImage: "folder.badge.gearshape", action: model.chooseOutputFolder)
                    .accessibilityIdentifier(RecorderActionID.recoveryCenterRestoreAccess)
                    .background(
                        RecorderDestinationAccessibilityMarker(
                            identifier: RecorderActionID.recoveryCenterRestoreAccess
                        )
                    )
            }
        }
    }

    private func sourceLabel(for source: RecordingSource) -> String {
        switch source {
        case .manual: "Manual recording"
        case .teamsAutomatic: "Automatic meeting recording"
        case .webinar: "Webinar recording"
        case .imported: "Imported recording"
        }
    }
}

private enum RecoveryCenterGroup: CaseIterable {
    case publishingOrPending
    case waitingForDestination
    case needsAttention

    var title: String {
        switch self {
        case .publishingOrPending: "Publishing / Pending"
        case .waitingForDestination: "Waiting for destination"
        case .needsAttention: "Needs attention"
        }
    }

    var symbol: String {
        switch self {
        case .publishingOrPending: "arrow.up.doc"
        case .waitingForDestination: "clock"
        case .needsAttention: "exclamationmark.triangle"
        }
    }

    var stateLabel: String { title }

    var identifier: String {
        switch self {
        case .publishingOrPending: "publishing-pending"
        case .waitingForDestination: "waiting-destination"
        case .needsAttention: "needs-attention"
        }
    }

    func contains(_ item: RecoveryCenterItem) -> Bool {
        switch (self, item.state) {
        case (.publishingOrPending, .publishingOrPending),
             (.waitingForDestination, .waitingForDestination),
             (.needsAttention, .needsAttention): true
        default: false
        }
    }
}
