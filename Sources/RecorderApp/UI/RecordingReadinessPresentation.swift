import Foundation

struct RecordingReadinessIssuePresentation: Equatable {
    let message: String
    let repairAction: RecordingReadinessRepairAction?
}

struct RecordingReadinessPresentation: Equatable {
    enum Tone: Equatable {
        case ready
        case checking
        case warning
        case blocked
    }

    let title: String
    let tone: Tone
    let issues: [RecordingReadinessIssuePresentation]
    let requestID: UUID?
    let showsStartAnyway: Bool
    let showsCancel: Bool

    static func make(state: RecordingPreflightState) -> Self {
        switch state {
        case .idle:
            return .init(
                title: "Ready to record",
                tone: .ready,
                issues: [],
                requestID: nil,
                showsStartAnyway: false,
                showsCancel: false
            )
        case let .checking(request):
            return .init(
                title: "Checking recording readiness…",
                tone: .checking,
                issues: [],
                requestID: request.id,
                showsStartAnyway: false,
                showsCancel: true
            )
        case let .ready(request):
            return .init(
                title: "Ready to record",
                tone: .ready,
                issues: [],
                requestID: request.id,
                showsStartAnyway: false,
                showsCancel: false
            )
        case let .warning(request, issues):
            return .init(
                title: "Ready with warnings",
                tone: .warning,
                issues: issues.map {
                    .init(message: $0.message, repairAction: $0.repairAction)
                },
                requestID: request.id,
                showsStartAnyway: true,
                showsCancel: true
            )
        case let .blocked(request, issues):
            return .init(
                title: "Cannot record safely",
                tone: .blocked,
                issues: issues.map {
                    .init(message: $0.message, repairAction: $0.repairAction)
                },
                requestID: request.id,
                showsStartAnyway: false,
                showsCancel: true
            )
        }
    }

    static func currentSession(warnings: [RecordingReadinessIssue]) -> Self {
        .init(
            title: "Recording started with warnings",
            tone: .warning,
            issues: warnings.map {
                .init(message: $0.message, repairAction: $0.repairAction)
            },
            requestID: nil,
            showsStartAnyway: false,
            showsCancel: false
        )
    }
}
