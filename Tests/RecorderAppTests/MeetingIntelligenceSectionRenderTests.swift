import AppKit
import Combine
import SwiftUI
import XCTest
@testable import RecorderApp

@MainActor
final class MeetingIntelligenceSectionRenderTests: XCTestCase {
    func testEditControllerCancelNeverSubmitsAndDiscardsDraft() {
        let controller = MeetingIntelligenceEditController()
        let identity = snapshot(1, phase: .ready, title: "Current title").identity
        controller.begin(projection: editableReadyPresentation(), identity: identity)
        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")

        XCTAssertTrue(controller.isEditing)
        controller.cancel()

        XCTAssertFalse(controller.isEditing)
        XCTAssertNil(controller.submit())
    }

    func testEditControllerDisablesUnchangedDraftAndGuardsSubmit() {
        let controller = MeetingIntelligenceEditController()
        let projection = editableReadyPresentation()
        controller.begin(
            projection: projection,
            identity: snapshot(1, phase: .ready, title: "Current title").identity
        )

        XCTAssertTrue(controller.isSaveDisabled)
        XCTAssertNil(controller.submit())
    }

    func testEditControllerAllowsOnlyOneSubmitWhileSaving() {
        let controller = MeetingIntelligenceEditController()
        controller.begin(
            projection: editableReadyPresentation(),
            identity: snapshot(1, phase: .ready, title: "Current title").identity
        )
        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")

        let first = controller.submit()
        let duplicate = controller.submit()

        XCTAssertNotNil(first)
        XCTAssertTrue(controller.isSaving)
        XCTAssertTrue(controller.isSaveDisabled)
        XCTAssertNil(duplicate)
    }

    func testEditControllerSubmissionCapturesCurrentTranscriptFenceForStaleArtifact() throws {
        let artifact = MeetingIntelligenceArtifact(
            schemaVersion: MeetingIntelligenceArtifact.currentSchemaVersion,
            summary: "Older summary",
            suggestedTitle: "Older title",
            sourceTranscriptSHA256: "sha256:" + String(repeating: "a", count: 64),
            sourceTranscriptByteCount: 42,
            model: "gpt-test",
            generatedAt: Date(timeIntervalSince1970: 1),
            intent: .generate,
            contentOrigin: .generated,
            editedAt: nil
        )
        let currentTranscriptRevision = TranscriptDocumentRevision(
            sha256: "sha256:" + String(repeating: "b", count: 64),
            byteCount: 84
        )
        let controller = MeetingIntelligenceEditController()
        controller.begin(
            projection: editablePresentation(
                for: artifact,
                phase: .stale,
                transcriptRevision: currentTranscriptRevision
            ),
            identity: snapshot(1, phase: .ready, title: "Current title").identity
        )
        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")

        let submission = try XCTUnwrap(controller.submit())

        XCTAssertEqual(submission.capturedTranscriptRevision, currentTranscriptRevision)
        XCTAssertNotEqual(submission.capturedTranscriptRevision.sha256, submission.artifact.sourceTranscriptSHA256)
        XCTAssertNotEqual(submission.capturedTranscriptRevision.byteCount, submission.artifact.sourceTranscriptByteCount)
    }

    func testEditControllerValidationAndStorageFailuresKeepDrafts() {
        let controller = MeetingIntelligenceEditController()
        controller.begin(
            projection: editableReadyPresentation(),
            identity: snapshot(1, phase: .ready, title: "Current title").identity
        )

        controller.edit(summary: " ", suggestedTitle: "Draft title")
        XCTAssertNil(controller.submit())
        XCTAssertEqual(controller.draftSummary, " ")
        XCTAssertEqual(controller.draftSuggestedTitle, "Draft title")
        XCTAssertEqual(controller.editStatus, "Enter a valid summary before saving.")

        controller.edit(summary: "Draft summary", suggestedTitle: ".")
        XCTAssertNil(controller.submit())
        XCTAssertEqual(controller.draftSummary, "Draft summary")
        XCTAssertEqual(controller.draftSuggestedTitle, ".")
        XCTAssertEqual(controller.editStatus, "Enter a valid suggested title before saving.")

        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")
        let request = try! XCTUnwrap(controller.submit())
        controller.receiveOutcome(.failed("storage"), for: request.attemptID)

        XCTAssertTrue(controller.isEditing)
        XCTAssertFalse(controller.isSaving)
        XCTAssertEqual(controller.draftSummary, "Draft summary")
        XCTAssertEqual(controller.draftSuggestedTitle, "Draft title")
        XCTAssertEqual(controller.editStatus, "Could not save the edits. Your draft is still here. Try again.")
    }

    func testEditControllerSavedOutcomeExitsOnlyAfterMatchingProjection() throws {
        let original = editableReadyPresentation()
        let identity = snapshot(1, phase: .ready, title: "Current title").identity
        let controller = MeetingIntelligenceEditController()
        controller.begin(projection: original, identity: identity)
        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")
        let request = try XCTUnwrap(controller.submit())
        let saved = artifact(from: try XCTUnwrap(original.editableContent?.artifact), summary: "Draft summary", title: "Draft title")

        controller.receiveOutcome(.saved(saved), for: request.attemptID)

        XCTAssertTrue(controller.isEditing)
        XCTAssertFalse(controller.isSaving)

        controller.observeProjection(editablePresentation(for: saved), identity: identity)

        XCTAssertFalse(controller.isEditing)
        XCTAssertNil(controller.editStatus)
    }

    func testEditControllerArtifactReplacementExitsEditAndRejectsLateResponse() throws {
        let original = editableReadyPresentation()
        let identity = snapshot(1, phase: .ready, title: "Current title").identity
        let controller = MeetingIntelligenceEditController()
        controller.begin(projection: original, identity: identity)
        controller.edit(summary: "Old draft", suggestedTitle: "Old title")
        let request = try XCTUnwrap(controller.submit())
        let replacement = artifact(from: try XCTUnwrap(original.editableContent?.artifact), summary: "Canonical summary", title: "Canonical title")

        controller.observeProjection(editablePresentation(for: replacement), identity: identity)

        XCTAssertFalse(controller.isEditing)
        XCTAssertFalse(controller.isSaving)
        XCTAssertEqual(controller.editStatus, "Edit conflict: latest content loaded.")

        controller.receiveOutcome(.saved(replacement), for: request.attemptID)

        XCTAssertFalse(controller.isEditing)
        XCTAssertEqual(controller.editStatus, "Edit conflict: latest content loaded.")
    }

    func testEditControllerConflictFirstShowsReloadingUntilCanonicalReplacement() throws {
        let original = editableReadyPresentation()
        let identity = snapshot(1, phase: .ready, title: "Current title").identity
        let controller = MeetingIntelligenceEditController()
        controller.begin(projection: original, identity: identity)
        controller.edit(summary: "Old draft", suggestedTitle: "Old title")
        let request = try XCTUnwrap(controller.submit())
        let replacement = artifact(
            from: try XCTUnwrap(original.editableContent?.artifact),
            summary: "Canonical summary",
            title: "Canonical title"
        )

        controller.receiveOutcome(.conflict("stale"), for: request.attemptID)

        XCTAssertFalse(controller.isEditing)
        XCTAssertFalse(controller.isSaving)
        XCTAssertTrue(controller.editStatus?.localizedCaseInsensitiveContains("reloading") == true)
        XCTAssertFalse(controller.editStatus?.localizedCaseInsensitiveContains("latest") == true)

        controller.observeProjection(original, identity: identity)

        XCTAssertTrue(controller.editStatus?.localizedCaseInsensitiveContains("reloading") == true)
        XCTAssertFalse(controller.editStatus?.localizedCaseInsensitiveContains("latest") == true)

        controller.observeProjection(editablePresentation(for: replacement), identity: identity)

        XCTAssertEqual(controller.editStatus, "Edit conflict: latest content loaded.")
        controller.receiveOutcome(.saved(replacement), for: request.attemptID)
        XCTAssertEqual(controller.editStatus, "Edit conflict: latest content loaded.")
        controller.begin(projection: editablePresentation(for: replacement), identity: identity)
        XCTAssertTrue(controller.isEditing)
        XCTAssertEqual(controller.draftSummary, "Canonical summary")
        XCTAssertEqual(controller.draftSuggestedTitle, "Canonical title")
    }

    func testEditControllerIdentityMismatchGuardsAndInvalidatesSubmit() throws {
        let controller = MeetingIntelligenceEditController()
        controller.begin(
            projection: editableReadyPresentation(),
            identity: snapshot(1, sessionID: "session-1", phase: .ready, title: "Current title").identity
        )
        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")
        let oldIdentity = snapshot(1, sessionID: "session-1", phase: .ready, title: "Current title").identity
        let newIdentity = snapshot(2, sessionID: "session-2", phase: .ready, title: "Other title").identity
        let request = try XCTUnwrap(controller.submit())

        let newProjection = editableReadyPresentation()
        controller.observeProjection(newProjection, identity: newIdentity)

        XCTAssertFalse(controller.isEditing)
        XCTAssertFalse(controller.isSaving)
        XCTAssertNotEqual(oldIdentity, newIdentity)
        XCTAssertNil(controller.submit())
        controller.receiveOutcome(.saved(request.artifact), for: request.attemptID)
        XCTAssertNil(controller.editStatus)

        controller.begin(projection: newProjection, identity: newIdentity)
        XCTAssertTrue(controller.isEditing)
        XCTAssertEqual(controller.draftSummary, "Summary")
        XCTAssertEqual(controller.draftSuggestedTitle, "Suggested title")
    }

    func testEditControllerOnDisappearRejectsLateResponse() throws {
        let original = editableReadyPresentation()
        let identity = snapshot(1, phase: .ready, title: "Current title").identity
        let controller = MeetingIntelligenceEditController()
        controller.begin(projection: original, identity: identity)
        controller.edit(summary: "Draft summary", suggestedTitle: "Draft title")
        let request = try XCTUnwrap(controller.submit())

        controller.disappear()
        controller.receiveOutcome(.saved(try XCTUnwrap(original.editableContent?.artifact)), for: request.attemptID)

        XCTAssertFalse(controller.isEditing)
        XCTAssertFalse(controller.isSaving)
        XCTAssertNil(controller.editStatus)
    }

    func testArtifactReplacementRendersCanonicalReadOnlyProjectionAndConflictStatus() throws {
        let original = editableReadyPresentation()
        let state = MeetingIntelligenceSectionRenderState(presentation: original)
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        try host.click(RecorderActionID.meetingIntelligenceEdit)
        XCTAssertTrue(host.contains(RecorderActionID.meetingIntelligenceEditSummary))

        let base = try XCTUnwrap(original.editableContent?.artifact)
        state.presentation = editablePresentation(for: artifact(from: base, summary: "Canonical summary", title: "Canonical title"))
        host.renderWithoutWaitingForAnimationCompletion()

        XCTAssertFalse(host.contains(RecorderActionID.meetingIntelligenceEditSummary))
        XCTAssertTrue(host.contains(RecorderActionID.meetingIntelligenceSummary))
        XCTAssertTrue(host.contains(RecorderActionID.meetingIntelligenceSuggestedTitle))
        XCTAssertTrue(host.contains(RecorderActionID.meetingIntelligenceEditStatus))
    }

    func testPhaseMatrixExposesOnlyCurrentCommands() throws {
        try assertCommands(unconfirmedPresentation(), present: [RecorderActionID.meetingIntelligenceCheckAgain, RecorderActionID.meetingIntelligenceGenerate])
        try assertCommands(checkingPresentation(), present: [RecorderActionID.meetingIntelligenceCancel])
        try assertCommands(generatingPresentation(), present: [RecorderActionID.meetingIntelligenceCancel])
        try assertCommands(readyPresentation(), present: [RecorderActionID.meetingIntelligenceRegenerate])
        try assertCommands(stalePresentation(), present: [RecorderActionID.meetingIntelligenceRegenerate])
        try assertCommands(readyUnavailablePresentation(), present: [RecorderActionID.meetingIntelligenceCheckAgain, RecorderActionID.meetingIntelligenceRegenerate])
        try assertCommands(protectedReadyPresentation(), present: [RecorderActionID.meetingIntelligenceRegenerate, RecorderActionID.meetingIntelligenceApplyTitle])
        try assertCommands(recoveryPresentation(.failed), present: [RecorderActionID.meetingIntelligenceRetryGeneration])
        try assertCommands(recoveryPresentation(.cancelled), present: [RecorderActionID.meetingIntelligenceRetryGeneration])
        try assertCommands(recoveryPresentation(.interrupted), present: [RecorderActionID.meetingIntelligenceRetryGeneration])
        try assertCommands(recoveryPresentation(.failed, unavailable: true), present: [RecorderActionID.meetingIntelligenceCheckAgain, RecorderActionID.meetingIntelligenceRetryGeneration])
        try assertCommands(recoveryPresentation(.cancelled, unavailable: true), present: [RecorderActionID.meetingIntelligenceCheckAgain, RecorderActionID.meetingIntelligenceRetryGeneration])
        try assertCommands(recoveryPresentation(.interrupted, unavailable: true), present: [RecorderActionID.meetingIntelligenceCheckAgain, RecorderActionID.meetingIntelligenceRetryGeneration])
        try assertCommands(recoveryPresentation(.failed, unavailable: true, protected: true), present: [RecorderActionID.meetingIntelligenceCheckAgain, RecorderActionID.meetingIntelligenceRetryGeneration, RecorderActionID.meetingIntelligenceApplyTitle])
    }

    func testEditableReadyCardExposesEditAction() throws {
        let host = try MeetingIntelligenceSectionRenderHost(
            state: .init(presentation: editableReadyPresentation())
        )
        XCTAssertTrue(host.contains(RecorderActionID.meetingIntelligenceEdit))
        XCTAssertFalse(host.contains(RecorderActionID.meetingIntelligenceEditSummary))
        XCTAssertFalse(host.contains(RecorderActionID.meetingIntelligenceEditSuggestedTitle))
    }

    func testOutgoingGenerateIsImmediatelyStaleAndIncomingCancelIsImmediatelyRoutable() throws {
        let state = MeetingIntelligenceSectionRenderState(presentation: unconfirmedPresentation())
        let host = try MeetingIntelligenceSectionRenderHost(state: state)
        let outgoingGenerateFrame = try host.frame(RecorderActionID.meetingIntelligenceGenerate)

        state.presentation = generatingPresentation()
        host.renderWithoutWaitingForAnimationCompletion()
        host.click(at: outgoingGenerateFrame)
        XCTAssertFalse(state.invokedActions.contains("generate"))
        try host.click(RecorderActionID.meetingIntelligenceCancel)
        XCTAssertEqual(state.invokedActions.filter { $0 == "cancel" }.count, 1)
    }

    func testInitialReadyObservedSnapshotIsStatic() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: readyPresentation(),
            observedSnapshot: snapshot(1, phase: .ready, title: "Initial title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))
    }

    func testWorkingToReadyObservedSnapshotShowsCompletionFeedback() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: generatingPresentation(),
            observedSnapshot: snapshot(1, phase: .working, title: "Initial title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        state.presentation = readyPresentation()
        state.observedSnapshot = snapshot(2, phase: .ready, title: "Generated title")
        host.renderWithoutWaitingForAnimationCompletion()

        XCTAssertTrue(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))
    }

    func testDisappearingAfterFeedbackDoesNotReplayItOnReappearance() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: generatingPresentation(),
            observedSnapshot: snapshot(1, phase: .working, title: "Initial title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        state.presentation = readyPresentation()
        state.observedSnapshot = snapshot(2, phase: .ready, title: "Generated title")
        host.renderWithoutWaitingForAnimationCompletion()
        XCTAssertTrue(host.contains("meeting-intelligence.feedback.completion"))

        state.isVisible = false
        host.renderWithoutWaitingForAnimationCompletion()
        state.isVisible = true
        host.renderWithoutWaitingForAnimationCompletion()

        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))
    }

    func testNewerReadyTitleChangeShowsGeneratedTitleHighlight() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: readyPresentation(),
            observedSnapshot: snapshot(2, phase: .ready, title: "Generated title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        state.observedSnapshot = snapshot(3, phase: .ready, title: "Updated title")
        host.renderWithoutWaitingForAnimationCompletion()

        XCTAssertTrue(host.contains("meeting-intelligence.feedback.generated-title"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
    }

    func testProtectedReadyTitleChangeSuppressesObservedFeedback() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: protectedReadyPresentation(),
            observedSnapshot: snapshot(2, phase: .ready, title: "Generated title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        state.observedSnapshot = snapshot(3, phase: .ready, title: "Manual title", protected: true)
        host.renderWithoutWaitingForAnimationCompletion()

        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))
    }

    func testCrossSessionAndNonNewerObservedSnapshotsSuppressFeedback() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: readyPresentation(),
            observedSnapshot: snapshot(3, phase: .ready, title: "Current title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state)

        state.observedSnapshot = snapshot(4, sessionID: "session-2", phase: .ready, title: "Other session")
        host.renderWithoutWaitingForAnimationCompletion()
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))

        state.observedSnapshot = snapshot(3, sessionID: "session-2", phase: .ready, title: "Stale revision")
        host.renderWithoutWaitingForAnimationCompletion()
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))

        state.observedSnapshot = snapshot(3, sessionID: "session-2", phase: .ready, title: "Same revision")
        host.renderWithoutWaitingForAnimationCompletion()
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.generated-title"))
    }

    func testReduceMotionKeepsCompletionFeedbackAccessibleWithoutTravellingMotion() throws {
        let state = MeetingIntelligenceSectionRenderState(
            presentation: generatingPresentation(),
            observedSnapshot: snapshot(1, phase: .working, title: "Initial title")
        )
        let host = try MeetingIntelligenceSectionRenderHost(state: state, reduceMotion: true)

        state.presentation = readyPresentation()
        state.observedSnapshot = snapshot(2, phase: .ready, title: "Generated title")
        host.renderWithoutWaitingForAnimationCompletion()

        XCTAssertTrue(host.contains("meeting-intelligence.feedback.completion"))
        XCTAssertTrue(host.contains("meeting-intelligence.feedback.completion.static"))
        XCTAssertFalse(host.contains("meeting-intelligence.feedback.completion.draw-on"))
    }

    private func assertCommands(_ presentation: MeetingIntelligencePresentation, present: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        let host = try MeetingIntelligenceSectionRenderHost(state: .init(presentation: presentation))
        let all = [
            RecorderActionID.meetingIntelligenceCheckAgain,
            RecorderActionID.meetingIntelligenceGenerate,
            RecorderActionID.meetingIntelligenceCancel,
            RecorderActionID.meetingIntelligenceRegenerate,
            RecorderActionID.meetingIntelligenceRetryGeneration,
            RecorderActionID.meetingIntelligenceApplyTitle
        ]
        for identifier in all {
            XCTAssertEqual(host.contains(identifier), present.contains(identifier), "unexpected command visibility: \(identifier)", file: file, line: line)
        }
    }

    private func unconfirmedPresentation() -> MeetingIntelligencePresentation {
        .init(phase: .notGenerated, summary: nil, suggestedTitle: nil, statusMessage: "Could not verify model discovery.", model: nil, titleIsProtected: false, unavailableReason: .discoveryUnsupported)
    }

    private func checkingPresentation() -> MeetingIntelligencePresentation {
        .init(phase: .checkingAvailability, summary: nil, suggestedTitle: nil, statusMessage: "Checking…", model: nil, titleIsProtected: false, unavailableReason: nil)
    }

    private func generatingPresentation() -> MeetingIntelligencePresentation {
        .init(phase: .generating(.init(stage: .generatingFinal, current: 1, total: 1)), summary: "Existing summary", suggestedTitle: "Existing title", statusMessage: "Generating…", model: "gpt-test", titleIsProtected: false, unavailableReason: nil)
    }

    private func readyPresentation() -> MeetingIntelligencePresentation {
        .init(phase: .ready, summary: "Summary", suggestedTitle: "Suggested title", statusMessage: "Ready.", model: "gpt-test", titleIsProtected: false, unavailableReason: nil)
    }

    private func readyUnavailablePresentation() -> MeetingIntelligencePresentation {
        .init(phase: .ready, summary: "Summary", suggestedTitle: "Suggested title", statusMessage: "Availability changed.", model: "gpt-test", titleIsProtected: false, unavailableReason: .discoveryUnsupported)
    }

    private func stalePresentation() -> MeetingIntelligencePresentation {
        .init(phase: .stale, summary: "Older summary", suggestedTitle: "Older title", statusMessage: "Refresh when ready.", model: "gpt-test", titleIsProtected: false, unavailableReason: nil)
    }

    private func protectedReadyPresentation() -> MeetingIntelligencePresentation {
        .init(phase: .ready, summary: "Summary", suggestedTitle: "Suggested title", statusMessage: "Ready.", model: "gpt-test", titleIsProtected: true, unavailableReason: nil)
    }

    private func editableReadyPresentation() -> MeetingIntelligencePresentation {
        return editablePresentation(for: MeetingIntelligenceArtifact(
            schemaVersion: MeetingIntelligenceArtifact.currentSchemaVersion,
            summary: "Summary",
            suggestedTitle: "Suggested title",
            sourceTranscriptSHA256: "sha256:" + String(repeating: "b", count: 64),
            sourceTranscriptByteCount: 42,
            model: "gpt-test",
            generatedAt: Date(timeIntervalSince1970: 1),
            intent: .generate,
            contentOrigin: .generated,
            editedAt: nil
        ))
    }

    private func editablePresentation(
        for artifact: MeetingIntelligenceArtifact,
        phase: MeetingIntelligencePresentation.Phase = .ready,
        transcriptRevision: TranscriptDocumentRevision? = nil
    ) -> MeetingIntelligencePresentation {
        .init(
            phase: phase,
            summary: artifact.summary,
            suggestedTitle: artifact.suggestedTitle,
            statusMessage: "Ready.",
            model: artifact.model,
            titleIsProtected: true,
            unavailableReason: nil,
            editableContent: .init(
                artifact: artifact,
                transcriptRevision: transcriptRevision
            )
        )
    }

    private func artifact(from base: MeetingIntelligenceArtifact, summary: String, title: String) -> MeetingIntelligenceArtifact {
        .init(
            schemaVersion: base.schemaVersion,
            summary: summary,
            suggestedTitle: title,
            sourceTranscriptSHA256: base.sourceTranscriptSHA256,
            sourceTranscriptByteCount: base.sourceTranscriptByteCount,
            model: base.model,
            generatedAt: base.generatedAt,
            intent: base.intent,
            contentOrigin: .edited,
            editedAt: Date(timeIntervalSince1970: 2)
        )
    }

    private func recoveryPresentation(_ phase: MeetingIntelligencePresentation.Phase, unavailable: Bool = false, protected: Bool = false) -> MeetingIntelligencePresentation {
        .init(phase: phase, summary: "Summary", suggestedTitle: protected ? "Suggested title" : nil, statusMessage: "Try again.", model: "gpt-test", titleIsProtected: protected, unavailableReason: unavailable ? .discoveryUnsupported : nil)
    }

    private func snapshot(_ revision: UInt64, sessionID: String = "session-1", phase: RecorderObservedPhase, title: String, protected: Bool = false) -> RecorderObservedSnapshot {
        let folder = URL(fileURLWithPath: "/tmp/meeting-intelligence-render-\(sessionID)")
        let session = RecordingSession(
            id: folder,
            folderURL: folder,
            recordingURL: folder.appendingPathComponent("recording.m4a"),
            createdAt: .distantPast,
            duration: 0,
            fileSize: 0,
            metadata: .init()
        )
        return .init(
            featureRevision: revision,
            identity: MeetingIntelligenceSessionPresentationIdentity(session: session)!,
            phase: phase,
            displayedTitle: title,
            titleIsProtected: protected
        )
    }
}

@MainActor
private final class MeetingIntelligenceSectionRenderState: ObservableObject {
    @Published var presentation: MeetingIntelligencePresentation
    @Published var observedSnapshot: RecorderObservedSnapshot?
    @Published var isVisible = true
    var invokedActions: [String] = []

    init(presentation: MeetingIntelligencePresentation, observedSnapshot: RecorderObservedSnapshot? = nil) {
        self.presentation = presentation
        self.observedSnapshot = observedSnapshot
    }
}

private struct MeetingIntelligenceSectionRenderFixture: View {
    @ObservedObject var state: MeetingIntelligenceSectionRenderState
    let reduceMotion: Bool?

    var body: some View {
        Group {
            if state.isVisible {
                MeetingIntelligenceSectionView(
                    presentation: state.presentation,
                    observedSnapshot: state.observedSnapshot,
                    actions: .init(
                        generate: { state.invokedActions.append("generate") },
                        regenerate: { state.invokedActions.append("regenerate") },
                        checkAgain: { state.invokedActions.append("checkAgain") },
                        retryGeneration: { state.invokedActions.append("retry") },
                        cancel: { state.invokedActions.append("cancel") },
                        applySuggestedTitle: { state.invokedActions.append("apply") }
                    )
                )
            }
        }
        .environment(\.meetingIntelligenceReduceMotionOverride, reduceMotion)
    }
}

@MainActor
private final class MeetingIntelligenceSectionRenderHost {
    private let window: NSWindow
    private let hostingView: NSHostingView<MeetingIntelligenceSectionRenderFixture>

    init(state: MeetingIntelligenceSectionRenderState, reduceMotion: Bool? = nil) throws {
        hostingView = NSHostingView(rootView: .init(state: state, reduceMotion: reduceMotion))
        hostingView.frame = NSRect(x: 0, y: 0, width: 520, height: 260)
        window = NSWindow(contentRect: hostingView.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    isolated deinit {
        window.contentView = nil
        window.close()
    }

    func contains(_ identifier: String) -> Bool { marker(identifier) != nil }

    func frame(_ identifier: String) throws -> NSRect {
        guard let marker = marker(identifier) else { throw RenderError.missing(identifier) }
        return marker.convert(marker.bounds, to: nil)
    }

    func renderWithoutWaitingForAnimationCompletion() {
        hostingView.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    func click(_ identifier: String) throws { click(at: try frame(identifier)) }

    func click(at point: NSRect) {
        let location = NSPoint(x: point.midX, y: point.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            NSApp.sendEvent(event)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    private func marker(_ identifier: String) -> NSView? {
        descendants(of: hostingView).first { $0.accessibilityIdentifier() == identifier }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }

    private enum RenderError: Error { case missing(String) }
}
