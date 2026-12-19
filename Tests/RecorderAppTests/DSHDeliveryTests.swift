import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class DSHDeliveryTests: XCTestCase {
    let a = DSHWorkspace(id: "qa-a", customer: "QA", project: "Same")
    let b = DSHWorkspace(id: "qa-b", customer: "QA", project: "Same")
    let final = "[00:00:05] Speaker A：合成 QA 🙂\n[00:00:12] Mic：Synthetic meeting only.\n"
    let epoch = Date(timeIntervalSince1970: 100)

    private func publish(_ f: PostMeetingFixture, text: String) throws -> TeamsPostMeetingJob {
        let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "zh", chunkCount: 1,
            responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text), reasoningEffort: "high")
        _ = try TranscriptionArtifactPublisher().publish(rawText: "discard", finalText: text,
            manifest: manifest, logEvents: [.started, .completed], sessionFolder: f.folder)
        let hash = try XCTUnwrap(TeamsPostMeetingTranscriptSource.originalAstra(in: f.folder)).sha256
        try f.queue.enqueue(completion: f.completion(), workspace: f.workspace, enabled: true,
                            language: .cantonese, codexSince: 99)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        try f.queue.setStage(.ready, for: job.id, in: f.workspace, pendingDotSHA: hash, astraSHA: hash)
        return try XCTUnwrap(f.queue.jobs(in: f.workspace).first)
    }

    private func open(_ f: PostMeetingFixture, send: @escaping DSHDelivery.Send) -> DSHDelivery {
        let d = DSHDelivery(file: f.root.appendingPathComponent("dsh/queue.json"), send: send)
        d.resolve = { try f.queue.dshText($0, in: f.workspace, since: 100, codex: 99) }
        return d
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Delivery state timed out")
        throw DSHFailure.offline
    }

    private func ack(_ r: DSHRequest) -> DSHResponse {
        .init(v: 1, ok: true, workspaces: r.op == "workspaces" ? [a,b] : nil, meetingID: r.meetingID,
              workspaceID: r.workspaceID, revision: r.revision, sha256: r.sha256)
    }

    func testConsentPrivacyStaleSourceAndDuplicateCatalog() async throws {
        let f = try PostMeetingFixture(), job = try publish(f, text: final)
        var contacts = 0
        let d = open(f) { r in contacts += 1; return self.ack(r) }
        d.register([job], codex: 99)
        XCTAssertTrue(d.items.isEmpty)
        d.enable(true, now: Date().addingTimeInterval(20))
        d.register([job], codex: 99)
        XCTAssertTrue(d.items.isEmpty)
        d.enable(false)
        d.enable(true, now: epoch)
        d.privacy(true)
        d.register([job], codex: 99)
        d.refresh()
        XCTAssertTrue(d.items.isEmpty)
        XCTAssertEqual(contacts, 0)
        d.privacy(false)
        d.register([job], codex: 101)
        XCTAssertTrue(d.items.isEmpty)
        d.register([job], codex: 99)
        d.confirm([job.id], project: a)
        XCTAssertEqual(d.items.first?.phase, .waiting)
        XCTAssertThrowsError(try DSHResponse(v: 1, ok: true, workspaces: [a,a]).validate(.init(op: "workspaces")))
        d.refresh()
        try await wait { d.projects.count == 2 }
        try Data("unsaved or modified".utf8).write(to: TranscriptDocumentStore.editableURL(in: f.folder))
        d.confirm([job.id], project: b)
        try await wait { d.items.first?.phase == .blocked }
        XCTAssertEqual(contacts, 2)
        XCTAssertNil(d.items.first?.success)
        d.revoke(job.id)
        try await wait { d.items.first?.phase == .revoked }
        XCTAssertEqual(contacts, 3)
    }

    func testOfflinePrivacyWithdrawalAndRevisionRace() async throws {
        let f = try PostMeetingFixture()
        var job = try publish(f, text: final)
        var sent = [Int]()
        let d = open(f) { r in
            if r.op == "deliver" {
                sent.append(r.revision!)
                if r.revision == 1 { try? await Task.sleep(for: .seconds(2)) }
                else { throw DSHFailure.offline }
            }
            return self.ack(r)
        }
        d.enable(true, now: epoch)
        d.register([job], codex: 99)
        d.refresh()
        try await wait { d.projects.count == 2 }
        d.confirm([job.id], project: b)
        try await wait { !sent.isEmpty }
        let newer = self.final + "revision"
        job.astraCommitSHA = "sha256:" + DSHRequest.hash(Data(newer.utf8))
        d.resolve = { _ in newer }
        d.register([job], codex: 99)
        try await wait { d.items.first?.attempts == 1 }
        XCTAssertNil(d.items.first?.success)
        XCTAssertEqual(sent, [1,2])
        d.privacy(true)
        d.retry(job.id)
        d.enable(false)
        XCTAssertEqual(d.items.first?.phase, .withdrawing)
        d.privacy(false)
        try await wait { d.items.first?.phase == .revoked }
        XCTAssertEqual(sent, [1,2])
        d.enable(true)
        d.register([job], codex: 99)
        d.confirm([job.id], project: a)
        XCTAssertEqual(d.items.first?.phase, .revoked)
    }

    func testRevisionReplacesOldGrantAndDSHOnlyCommitDoesNotEnqueueDot() throws {
        let f = try PostMeetingFixture()
        try RecordingSessionMetadataStore.save(.init(source: .teamsAutomatic), in: f.folder)
        let session = RecordingSessionStore.session(for: f.folder, recordingURL: f.recording)
        let job = try publish(f, text: final)
        let dot = DotShareOutbox(root: f.root.appendingPathComponent("dot"))
        try dot.setSharingAllowed(true)
        let first = try XCTUnwrap(f.queue.enqueueAstraForDot(job, workspace: f.workspace, committedSHA: job.astraCommitSHA!,
            dotSince: 100, codexSince: 99, instructions: "QA", store: dot))
        try f.queue.recordDotRequest(first, for: job, in: f.workspace)
        func revise(_ text: String, enabled: Bool) throws -> TeamsPostMeetingJob {
            let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "zh", chunkCount: 1,
                responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text), reasoningEffort: "high")
            _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: text, manifest: manifest,
                logEvents: [.started, .completed], sessionFolder: f.folder)
            let revision = try TeamsPostMeetingTranscriptSource.reviewDocument(in: f.folder).revision
            try f.queue.rememberManualAstra(session: session, revision: revision, dotSince: 100, codexSince: 99)
            XCTAssertTrue(try f.queue.reconcileAstra(in: f.workspace, dotSince: 100, codexSince: 99, store: dot, dotEnabled: enabled))
            XCTAssertFalse(try f.queue.reconcileAstra(in: f.workspace, dotSince: 100, codexSince: 99, store: dot, dotEnabled: enabled))
            return try XCTUnwrap(f.queue.jobs(in: f.workspace).first)
        }
        let changed = try revise("second", enabled: true)
        XCTAssertTrue(try dot.deliveryStatus(id: first).withdrawn)
        XCTAssertNil(try f.queue.enqueueAstraForDot(job, workspace: f.workspace, committedSHA: job.astraCommitSHA!,
            dotSince: 100, codexSince: 99, instructions: "QA", store: dot))
        let second = try XCTUnwrap(f.queue.enqueueAstraForDot(changed, workspace: f.workspace, committedSHA: changed.astraCommitSHA!,
            dotSince: 100, codexSince: 99, instructions: "QA", store: dot))
        try f.queue.recordDotRequest(second, for: changed, in: f.workspace)
        XCTAssertEqual(try dot.readRequest(id: second).transcript, "second")
        try dot.revokeAutomatic(through: 100)
        let third = try revise("third", enabled: false)
        XCTAssertNil(third.pendingDotSHA)
        let d = open(f) { _ in XCTFail(); throw DSHFailure.offline }
        d.enable(true, now: epoch)
        d.register([third], codex: 99)
        XCTAssertEqual(try d.resolve?(XCTUnwrap(d.items.first)), "third")
        XCTAssertEqual(try dot.receipts().count, 2)
    }

    func testDualDeliveryLostReceiptRestartAndIndependentDot() async throws {
        try await dual(remote: false)
    }

    #if DEBUG
    func testSyntheticSSH() async throws {
        guard ProcessInfo.processInfo.environment["RECORDER_DSH_SYNTHETIC_QA"] == "1" else {
            throw XCTSkip("Requires the isolated temporary RecorderBridgeQA receiver")
        }
        try await dual(remote: true)
    }
    #endif

    private func dual(remote: Bool) async throws {
        let f = try PostMeetingFixture(), job = try publish(f, text: final)
        let digest = try XCTUnwrap(job.astraCommitSHA)
        let dot = DotShareOutbox(root: f.root.appendingPathComponent("dot"))
        try dot.setSharingAllowed(true)
        let id = try XCTUnwrap(f.queue.enqueueAstraForDot(job, workspace: f.workspace, committedSHA: digest,
            dotSince: 100, codexSince: 99, instructions: "Synthetic only", store: dot))
        try f.queue.recordDotRequest(id, for: job, in: f.workspace)
        let snapshot = try dot.readRequest(id: id)
        XCTAssertEqual("sha256:" + snapshot.transcriptSHA256, digest)
        XCTAssertEqual(snapshot.transcript, final)
        XCTAssertEqual(snapshot.meetingKey, DSHRequest.hash(Data(job.id.uuidString.utf8)))
        var accepted = Set<String>(), attempts = 0
        let send: DSHDelivery.Send = { r in
            var reply = self.ack(r)
            #if DEBUG
            if remote { reply = try await DSHTransport.syntheticQA(r) }
            #endif
            try reply.validate(r)
            if r.op == "deliver" {
                XCTAssertEqual(r.text, snapshot.transcript)
                XCTAssertEqual(r.sha256, snapshot.transcriptSHA256)
                XCTAssertEqual(r.workspaceID, "qa-b")
                accepted.insert("\(r.meetingID!):\(r.sha256!):\(r.workspaceID!):\(r.revision!)")
                attempts += 1
                if attempts == 1 { throw DSHFailure.offline }
            }
            return reply
        }
        let first = open(f, send: send)
        first.enable(true, now: epoch)
        first.register([job], codex: 99)
        first.refresh()
        try await wait { first.projects.count == 2 }
        let chosen = try XCTUnwrap(first.projects.first { $0.id == "qa-b" })
        first.confirm([job.id], project: chosen)
        try await wait { first.items.first?.attempts == 1 }
        first.stop()
        let queue = try Data(contentsOf: f.root.appendingPathComponent("dsh/queue.json"))
        XCTAssertFalse(String(decoding: queue, as: UTF8.self).contains("Synthetic meeting"))
        try dot.setSharingAllowed(false)
        let restarted = open(f, send: send)
        restarted.privacy(true)
        restarted.retry(job.id)
        XCTAssertEqual(attempts, 1)
        restarted.privacy(false)
        restarted.retry(job.id)
        try await wait { restarted.items.first?.phase == .confirmed }
        restarted.register([job], codex: 99)
        restarted.retry(job.id)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(accepted.count, 1)
        try dot.setSharingAllowed(true)
        XCTAssertEqual(try dot.receipts().count, 1)
        try verifyBridge(dot, root: f.root.appendingPathComponent("dot"), request: snapshot)
        restarted.revoke(job.id)
        try await wait { restarted.items.first?.phase == .revoked }
        XCTAssertNotNil(try dot.deliveryStatus(id: id).lastSuccess)
    }

    private func verifyBridge(_ store: DotShareOutbox, root: URL, request: DotShareRequest) throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/your_dot_bridge.py")
        func call(_ name: String, _ arguments: [String:String]) throws -> [String:Any] {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, "--outbox", root.path]
            process.standardInput = input; process.standardOutput = output
            try process.run()
            let body: [String:Any] = ["jsonrpc":"2.0", "id":1, "method":"tools/call",
                "params":["name":name, "arguments":arguments]]
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: body) + Data([10]))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String:Any])
            let result = try XCTUnwrap(envelope["result"] as? [String:Any])
            return try XCTUnwrap(result["structuredContent"] as? [String:Any])
        }
        let payload = try call("recorder_get_shared_transcript", ["request_id":request.id])
        let text = try XCTUnwrap(payload["transcript"] as? String)
        XCTAssertEqual(text, request.transcript)
        XCTAssertNil(try store.deliveryStatus(id: request.id).lastSuccess)
        _ = try call("recorder_ack_shared_transcript", ["request_id":request.id,
                     "transcript_sha256":DSHRequest.hash(Data(text.utf8))])
        XCTAssertNotNil(try store.deliveryStatus(id: request.id).lastSuccess)
    }
}
