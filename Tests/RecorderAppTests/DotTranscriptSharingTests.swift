import CryptoKit
import Darwin
import XCTest
@testable import RecorderApp

final class DotTranscriptSharingTests: XCTestCase {
    func testOnlyTerminalDotReceiptFailuresTriggerProcessingAlert() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DotShareOutbox(root: root)
        let initial = try store.enqueue(request())
        XCTAssertTrue(try store.failedRequests(ids: [initial.id]).isEmpty)
        let failure = DotShareReceipt(id: initial.id, meetingTitle: initial.meetingTitle,
            meetingStartedAt: initial.meetingStartedAt, state: .failed, attempts: 6, message: "Failure")
        let url = root.appendingPathComponent("receipts/").appendingPathComponent(initial.id + ".json")
        try JSONEncoder().encode(failure).write(to: url)
        XCTAssertEqual(try store.failedRequests(ids: [initial.id]), [initial.id])
        XCTAssertTrue(try store.failedRequests(ids: []).isEmpty)
    }

    @MainActor
    func testAstraOnlyRejectsUnverifiedTextInBothHandoffRoutes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(true, forKey: "dotRetrievalConfigured")
        defaults.set(true, forKey: "dotAstraOnly")
        let model = AppModel(defaults: defaults,
            appPaths: AppPaths(homeDirectory: root, applicationSupportRoot: root),
            performStartupWork: false,
            dotManualSharingClient: .init(copyText: { _ in XCTFail("clipboard"); return false },
                                          openURL: { _ in XCTFail("browser"); return false }))
        let feature = model.dotSharingFeature
        let live = try request(transcript: "Live captions")
        let outcome = await feature.handoffConfirmed(live)
        XCTAssertFalse(outcome.accepted)
        XCTAssertTrue(outcome.message.contains("Astra"))
        XCTAssertFalse(feature.prepareManualSend(live).accepted)
        XCTAssertTrue(try feature.store.receipts().isEmpty)
    }

    @MainActor
    func testAstraOnlyRequiresOriginalHighTranscriptEvenWhenLiveExists() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let feature = DotSharingFeatureModel(store: .init(root: root.appendingPathComponent("outbox")),
            privacyPolicy: PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            manualSharingClient: .init(copyText: { _ in XCTFail("clipboard"); return false },
                                       openURL: { _ in XCTFail("browser"); return false }),
            pluginHandoffAvailable: true, astraOnly: true)
        let live = try request(transcript: "Live captions")
        let final = try request(transcript: "Astra 會後稿")
        try Data(live.transcript.utf8).write(to: folder.appendingPathComponent(TranscriptDocumentStore.liveFinalName))
        func publish(_ model: String, _ effort: String) throws {
            let manifest = TranscriptionPublicationManifest(model: model, language: "en", chunkCount: 1,
                responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: final.transcript),
                reasoningEffort: effort)
            _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: final.transcript,
                manifest: manifest, logEvents: [.started, .completed], sessionFolder: folder)
        }
        func blocked(_ item: DotShareRequest) async {
            let outcome = await feature.handoffConfirmed(item, sourceFolder: folder)
            XCTAssertFalse(outcome.accepted)
            XCTAssertTrue(outcome.message.contains("Astra"))
            XCTAssertFalse(feature.prepareManualSend(item, sourceFolder: folder).accepted)
        }
        await blocked(live)
        try publish("other", "high")
        await blocked(final)
        try publish("gpt-6.3-astra", "low")
        await blocked(final)
        try publish("gpt-6.3-astra", "high")
        await blocked(live)
        let edited = try request(transcript: "Edited transcript")
        await blocked(edited)
        XCTAssertTrue(try feature.store.receipts().isEmpty)
        let sent = await feature.handoffConfirmed(final, sourceFolder: folder)
        XCTAssertEqual(sent.route, .pluginOutbox)
        try Data(edited.transcript.utf8).write(to: TranscriptDocumentStore.editableURL(in: folder))
        await blocked(edited)
        await blocked(final)
        XCTAssertEqual(try feature.store.receipts().count, 1)
        XCTAssertEqual(try feature.store.readRequest(id: final.id), final)
    }

    @MainActor
    func testDirectDotDoesNotCopyOrOpenBrowserAndDeduplicates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let feature = DotSharingFeatureModel(store: .init(root: root), privacyPolicy: policy,
            manualSharingClient: .init(copyText: { _ in XCTFail("clipboard"); return false },
                                       openURL: { _ in XCTFail("browser"); return false }), pluginHandoffAvailable: true)
        let transcript = try request()
        for _ in 0..<2 {
            let outcome = await feature.handoffConfirmed(transcript)
            XCTAssertEqual(outcome.route, .pluginOutbox)
            XCTAssertTrue(outcome.message.contains("已排隊"))
        }
        XCTAssertEqual(try feature.store.receipts().count, 1)
        XCTAssertEqual(try feature.store.readRequest(id: transcript.id), transcript)
    }

    func testManualMessagePreservesFullUnicodeTextTaskAndMeetingDetails() throws {
        let text = String(repeating: "完整內容🙂\n", count: 20_000) + "END OF FULL TRANSCRIPT\n"
        let value = try request(transcript: text, instructions: "List decisions\nKeep exact deadlines")
        XCTAssertTrue(value.manualMessage.contains("Recorder request ID: \(value.id)"))
        XCTAssertTrue(value.manualMessage.contains("Meeting: \(value.meetingTitle)"))
        XCTAssertTrue(value.manualMessage.contains("Meeting date/time: \(value.meetingStartedAt)"))
        XCTAssertTrue(value.manualMessage.contains("Time zone: Asia/Hong_Kong"))
        XCTAssertTrue(value.manualMessage.contains("List decisions\nKeep exact deadlines"))
        XCTAssertTrue(value.manualMessage.hasSuffix(text))
    }

    @MainActor
    func testManualSendCopiesThenOpensDotWithoutCreatingOutboxRequest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        var copied: String?, opened: URL?, order: [String] = []
        let feature = DotSharingFeatureModel(store: .init(root: root), privacyPolicy: policy,
            manualSharingClient: .init(copyText: { copied = $0; order.append("copy"); return true },
                                       openURL: { opened = $0; order.append("open"); return true }))
        let value = try request(transcript: "Full unsaved text🙂\n", instructions: "Find decisions\nInclude dates")
        let outcome = feature.prepareManualSend(value)
        XCTAssertTrue(outcome.accepted)
        XCTAssertEqual(copied, value.manualMessage)
        XCTAssertEqual(opened?.absoluteString, "https://chatgpt.com/dots/home")
        XCTAssertEqual(order, ["copy", "open"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testPrivacyModeAndClipboardFailureBlockManualHandoff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        var copies = 0, opens = 0
        let feature = DotSharingFeatureModel(store: .init(root: root), privacyPolicy: policy,
            manualSharingClient: .init(copyText: { _ in copies += 1; return false },
                                       openURL: { _ in opens += 1; return true }))
        policy.setEnabled(true)
        XCTAssertFalse(feature.prepareManualSend(try request()).accepted)
        XCTAssertEqual(copies, 0)
        policy.setEnabled(false)
        XCTAssertFalse(feature.prepareManualSend(try request()).accepted)
        XCTAssertEqual(copies, 1)
        XCTAssertEqual(opens, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testConfirmedMeetingFallsBackToManualWithStableReceiptAndNoQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        var copies: [String] = []
        let feature = DotSharingFeatureModel(store: .init(root: root), privacyPolicy: policy,
            manualSharingClient: .init(copyText: { copies.append($0); return true }, openURL: { _ in false }))
        let value = try request(transcript: "Synthetic fixture only.\n", instructions: "Summarize this fixture.")
        XCTAssertFalse(feature.pluginHandoffAvailable)
        let first = await feature.handoffConfirmed(value)
        let second = await feature.handoffConfirmed(value)
        XCTAssertTrue(first.accepted)
        XCTAssertEqual(first.route, .manualCopy)
        XCTAssertEqual(first.requestID, value.id)
        XCTAssertEqual(second.requestID, first.requestID)
        XCTAssertEqual(copies, [value.manualMessage, value.manualMessage])
        XCTAssertTrue(first.message.contains("press Send"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        policy.setEnabled(true)
        let blocked = await feature.handoffConfirmed(value)
        XCTAssertFalse(blocked.accepted)
        XCTAssertNil(blocked.requestID)
        XCTAssertNil(blocked.route)
        XCTAssertEqual(copies.count, 2)
    }

    func testOriginalRecordingNameProvidesMeetingTimeInsteadOfCopiedFolderDate() throws {
        let session = session(named: "meeting-2026-10-06-090032-E5E0E53E-0FB4-41BC-90B0-C3754F563D8C")
        let start = try XCTUnwrap(DotShareDraft.recordingStart(for: session, timeZoneID: "Asia/Hong_Kong"))
        let request = try DotShareRequest.make(title: "Morning meeting", meetingStart: start,
            timeZoneID: "Asia/Hong_Kong", instructions: "List decisions", transcript: "Full transcript")
        XCTAssertEqual(request.meetingStartedAt, "2026-10-06T09:00:32+08:00")
        XCTAssertNotEqual(start, session.createdAt)
    }

    func testImportedRecordingDoesNotInventMeetingTimeFromImportDate() {
        let imported = session(named: "manual-2026-10-12-101500-ABC", source: .imported)
        XCTAssertNil(DotShareDraft.recordingStart(for: imported, timeZoneID: "Asia/Hong_Kong"))
    }

    func testSnapshotPreservesEntireUnicodeTranscriptAndUserInstructions() throws {
        let transcript = String(repeating: "[00:01:02] 開會內容🙂\n", count: 20_000)
        let request = try request(transcript: transcript, instructions: "Focus on ExampleCo\nInclude unresolved items")
        XCTAssertEqual(request.transcript, transcript)
        XCTAssertEqual(request.instructions, "Focus on ExampleCo\nInclude unresolved items")
        XCTAssertEqual(request.transcriptByteCount, transcript.utf8.count)
        XCTAssertEqual(request.transcriptSHA256,
            SHA256.hash(data: Data(transcript.utf8)).map { String(format: "%02x", $0) }.joined())
        let data = try JSONEncoder().encode(request)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(wire["meeting_time_zone"] as? String, "Asia/Hong_Kong")
        XCTAssertEqual(wire["meeting_started_at"] as? String, request.meetingStartedAt)
        XCTAssertEqual(wire["transcript"] as? String, transcript)
        XCTAssertNil(wire["recording_url"])
        XCTAssertNil(wire["folder_url"])
    }

    func testSameConfirmedContentHasStableIDButChangedTaskHasNewID() throws {
        XCTAssertEqual(try request().id, try request().id)
        XCTAssertNotEqual(try request().id, try request(instructions: "Extract deadlines").id)
        XCTAssertNotEqual(try request().id, try request(transcript: "Edited").id)
    }

    func testInvalidTimeZoneAndEmptyTranscriptAreRejected() {
        XCTAssertThrowsError(try DotShareRequest.make(title: "Meeting", meetingStart: Date(),
            timeZoneID: "Unknown/Place", instructions: "", transcript: "Text"))
        XCTAssertThrowsError(try request(transcript: " \n"))
    }

    func testOutboxSurvivesRestartDeduplicatesAndUsesOwnerOnlyFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DotShareOutbox(root: root)
        try store.setSharingAllowed(true)
        let original = try request()
        let first = try store.enqueue(original)
        XCTAssertEqual(first.state, .waitingForConnection)
        XCTAssertEqual(try DotShareOutbox(root: root).enqueue(original).id, first.id)
        XCTAssertEqual(try store.receipts().count, 1)
        XCTAssertEqual(try store.readRequest(id: original.id), original)
        let path = root.appendingPathComponent("requests/\(original.id).json")
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try store.receipts().first?.meetingStartedAt, original.meetingStartedAt)
    }

    func testUnsafeOutboxSymlinkIsRejectedWithoutWritingTarget() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("target")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try DotShareOutbox(root: link).enqueue(request()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    func testSwiftConfirmedSnapshotIsReadableThroughActualPythonMCPStdio() throws {
        try verifySnapshotRead(automatic: false)
    }

    func testSwiftAutomaticSnapshotIsReadableThroughActualPythonMCPStdio() throws {
        try verifySnapshotRead(automatic: true)
    }

    private func verifySnapshotRead(automatic: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DotShareOutbox(root: root)
        try store.setSharingAllowed(true)
        let original = try request(transcript: "Complete transcript🙂\n第二行\n", instructions: "List decisions\nInclude dates")
        if automatic {
            _ = try store.enqueueAutomatic(original, meetingID: "synthetic", authorizedSince: 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("requests/\(original.id).json").path))
        } else {
            _ = try store.enqueue(original)
        }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/your_dot_bridge.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--outbox", root.path]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        try process.run()
        let rpc: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "recorder_get_shared_transcript", "arguments": ["request_id": original.id]]]
        var line = try JSONSerialization.data(withJSONObject: rpc)
        line.append(10)
        try input.fileHandleForWriting.write(contentsOf: line)
        try input.fileHandleForWriting.close()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(payload["transcript"] as? String, original.transcript)
        XCTAssertEqual(payload["instructions"] as? String, original.instructions)
        XCTAssertEqual(payload["meeting_started_at"] as? String, original.meetingStartedAt)
        XCTAssertEqual(payload["meeting_time_zone"] as? String, "Asia/Hong_Kong")
        XCTAssertEqual(payload["transcript_sha256"] as? String, original.transcriptSHA256)
        XCTAssertTrue(payload["next_offset"] is NSNull)
        let status = try store.deliveryStatus(id: original.id)
        XCTAssertNotNil(status.servedAt)
        XCTAssertNil(status.lastSuccess)
    }

    func testAutomaticDotSupersessionAndConsentDoNotRevokeManualCopies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DotShareOutbox(root: root)
        try store.setSharingAllowed(true)
        let first = try request(transcript: "v1")
        let next = try request(transcript: "v2")
        let shared = try request(transcript: "manually approved")
        let preexisting = try request(transcript: "previously shared")
        _ = try store.enqueue(preexisting)
        _ = try store.enqueueAutomatic(preexisting, meetingID: "old", authorizedSince: 1)
        _ = try store.enqueueAutomatic(shared, meetingID: "both", authorizedSince: 1)
        _ = try store.enqueue(shared)
        _ = try store.enqueueAutomatic(first, meetingID: "meeting", authorizedSince: 1)
        _ = try store.enqueueAutomatic(next, meetingID: "meeting", authorizedSince: 1)
        XCTAssertTrue(try store.deliveryStatus(id: first.id).withdrawn)
        XCTAssertThrowsError(try store.readRequest(id: first.id))
        XCTAssertFalse(try store.deliveryStatus(id: next.id).withdrawn)
        XCTAssertThrowsError(try store.enqueueAutomatic(first, meetingID: "meeting", authorizedSince: 1))
        try store.revokeAutomatic(through: 1)
        let restarted = DotShareOutbox(root: root)
        XCTAssertTrue(try restarted.deliveryStatus(id: next.id).withdrawn)
        XCTAssertFalse(try restarted.deliveryStatus(id: shared.id).withdrawn)
        XCTAssertFalse(try restarted.deliveryStatus(id: preexisting.id).withdrawn)
        let another = try request(transcript: "another")
        XCTAssertThrowsError(try restarted.enqueueAutomatic(another, meetingID: "other", authorizedSince: 1))
        _ = try restarted.enqueueAutomatic(another, meetingID: "other", authorizedSince: 2)
        try restarted.supersede(id: another.id)
        XCTAssertTrue(try restarted.deliveryStatus(id: another.id).withdrawn)
    }

    func testDotReadbackAndRetryStayIndependentFromWebhookState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DotShareOutbox(root: root)
        let snapshot = try request()
        let initial = try store.enqueue(snapshot)
        let id = initial.id
        let path = root.appendingPathComponent("receipts/\(id).json")
        func webhook(_ state: DotShareDeliveryState) throws {
            let receipt = DotShareReceipt(id: id, meetingTitle: initial.meetingTitle,
                meetingStartedAt: initial.meetingStartedAt, state: state, attempts: 6, message: "")
            try JSONEncoder().encode(receipt).write(to: path)
        }
        try webhook(.delivered)
        XCTAssertNil(try store.deliveryStatus(id: id).lastSuccess)
        try webhook(.failed)
        try store.setSharingAllowed(false)
        XCTAssertThrowsError(try store.retryDelivery(id: id))
        try store.setSharingAllowed(true)
        try store.retryDelivery(id: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("retry/\(id).json").path))
        let directory = root.appendingPathComponent("readback")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let record: [String: Any] = ["id": id, "transcript_sha256": snapshot.transcriptSHA256,
                                     "through": snapshot.transcript.unicodeScalars.count,
                                     "served_at": 100, "confirmed_at": 110]
        let data = try JSONSerialization.data(withJSONObject: record)
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.appendingPathComponent(id + ".json").path,
                                                     contents: data, attributes: [.posixPermissions: 0o600]))
        let status = try DotShareOutbox(root: root).deliveryStatus(id: id)
        XCTAssertEqual(status.lastSuccess, Date(timeIntervalSince1970: 110))
        XCTAssertFalse(status.canRetry)
        XCTAssertThrowsError(try store.retryDelivery(id: id))
        XCTAssertTrue(try store.failedRequests(ids: [id]).isEmpty)
    }

    @MainActor
    func testAppModelPrivacyToggleImmediatelyPausesBridgePolicy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let model = AppModel(defaults: defaults,
            appPaths: AppPaths(homeDirectory: root, applicationSupportRoot: root),
            performStartupWork: false)
        model.dotSharingFeature.start()
        _ = try model.dotSharingFeature.store.enqueue(request())
        XCTAssertTrue(try model.dotSharingFeature.store.sharingAllowed())
        model.setPrivacyModeEnabled(true)
        XCTAssertFalse(try model.dotSharingFeature.store.sharingAllowed())
        model.setPrivacyModeEnabled(false)
        XCTAssertTrue(try model.dotSharingFeature.store.sharingAllowed())
    }

    @MainActor
    func testPrivacyModeBlocksEnqueueAndPausesAlreadyConfirmedRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let policy = PrivacyModePolicy(defaults: defaults)
        let feature = DotSharingFeatureModel(store: .init(root: root), privacyPolicy: policy, pluginHandoffAvailable: true)
        policy.setEnabled(true)
        let blocked = await feature.handoffConfirmed(try request())
        XCTAssertFalse(blocked.accepted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        policy.setEnabled(false)
        let accepted = await feature.handoffConfirmed(try request())
        XCTAssertTrue(accepted.accepted)
        XCTAssertEqual(accepted.route, .pluginOutbox)
        XCTAssertEqual(accepted.requestID, try request().id)
        policy.setEnabled(true)
        feature.synchronizePrivacyMode()
        XCTAssertFalse(try DotShareOutbox(root: root).sharingAllowed())
        XCTAssertEqual(try DotShareOutbox(root: root).receipts().count, 1)
    }

    private func request(transcript: String = "Full transcript", instructions: String = "List decisions") throws -> DotShareRequest {
        try .make(title: "Morning meeting", meetingStart: Date(timeIntervalSince1970: 1_791_230_432),
            timeZoneID: "Asia/Hong_Kong", instructions: instructions, transcript: transcript)
    }

    private func session(named name: String, source: RecordingSource = .manual) -> RecordingSession {
        let folder = URL(fileURLWithPath: "/tmp/\(name)")
        return .init(id: folder, folderURL: folder, recordingURL: folder.appendingPathComponent("recording.mp4"),
            createdAt: Date(), duration: 60, fileSize: 100, metadata: .init(source: source))
    }
}
