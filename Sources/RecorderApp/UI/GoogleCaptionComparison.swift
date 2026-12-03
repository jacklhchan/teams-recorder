import Foundation
import Combine

/// Independent, bounded intake: a stalled network stream cannot hold up the local recognizer.
@MainActor
final class GoogleCaptionComparison: ObservableObject {
    @Published private(set) var displayedConfirmed = ""
    @Published private(set) var displayedPartial = ""
    private(set) var partial = ""
    var onRows: (([CaptionUtterance], [CaptionUtterance], UUID) -> Void)?
    var text: String { [confirmed, partial].filter { !$0.isEmpty }.joined(separator: "\n") }
    private var drainWaiter: CheckedContinuation<Void, Never>?
    @Published private(set) var status = ""
    @Published private(set) var wasRequested = false
    private(set) var confirmed = ""
    private var id = UUID()
    private var process: Process?
    private var input: AsyncStream<CaptionAudioBlock>.Continuation?
    private(set) var finished = false

    private struct Event: Decodable {
        let committedRows: [CaptionUtterance]?
        let pendingRows: [CaptionUtterance]?
        let confirmed: String?
        let partial: String?
        let finished: Bool?
        let error: String?
    }

    func begin(project: String?, script: URL?) {
        cancel("Comparison ended.")
        id = UUID()
        partial = ""
        displayedConfirmed = ""
        displayedPartial = ""
        confirmed = ""
        status = ""
        finished = false
        wasRequested = project != nil
        guard let project else { return }
        let python = AppPaths.live.appSupportDirectory.appendingPathComponent("Google Speech 1/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              let script, FileManager.default.isReadableFile(atPath: script.path) else {
            status = "Google Speech SDK is missing."
            return
        }

        let child = Process(), stdin = Pipe(), stdout = Pipe()
        let writer = stdin.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            status = "Could not open the Google audio stream."
            return
        }
        child.executableURL = python
        child.arguments = ["-I", "-B", script.path, "google", project]
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch {
            status = "Could not start Google Speech."
            return
        }
        process = child
        status = "Connecting to Google…"
        let token = id
        let (stream, continuation) = AsyncStream.makeStream(of: CaptionAudioBlock.self, bufferingPolicy: .bufferingOldest(500))
        input = continuation
        Task.detached {
            defer { try? writer.close() }
            var encoder = CaptionPCMEncoder()
            do {
                for await block in stream { try writer.write(contentsOf: encoder.encode(block)) }
            } catch { /* The reader reports the service error or an unexpected EOF. */ }
        }
        Task.detached {
            do {
                for try await line in stdout.fileHandleForReading.bytes.lines {
                    let event = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                    await self.receive(event, token: token)
                }
            } catch { /* Handled by the same EOF path. */ }
            await self.didEnd(token)
        }
    }

    func offer(_ block: CaptionAudioBlock) {
        if case .dropped = input?.yield(block) {
            cancel("Google fell behind. Comparison is incomplete.")
        }
    }

    private func receive(_ event: Event, token: UUID) {
        guard token == id else { return }
        if let error = event.error { cancel(error); return }
        if event.finished == true { finished = true; status = "Finished"; return }
        guard let snapshot = event.confirmed else { return }
        if confirmed != snapshot {
            confirmed = snapshot
            displayedConfirmed = LiveCaptionPresentation.display(snapshot)
        }
        partial = event.partial ?? ""
        displayedPartial = LiveCaptionPresentation.display(partial)
        if let rows = event.committedRows { onRows?(rows, event.pendingRows ?? [], token) }
        status = "Transcribing · Google Chirp 2"
    }

    private func didEnd(_ token: UUID) {
        guard token == id else { return }
        if !finished { status = "Google stream ended early." }
        input?.finish()
        input = nil
        process = nil
        drainWaiter?.resume()
        drainWaiter = nil
    }

    func cancel(_ reason: String) {
        guard process != nil else { return }
        id = UUID()
        input?.finish()
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        drainWaiter?.resume()
        drainWaiter = nil
        status = reason
    }

    func finish() async {
        input?.finish()
        input = nil
        guard process != nil else { return }
        let token = id
        let deadline = Task {
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled && token == id { cancel("Google final response timed out.") }
        }
        await withCheckedContinuation { drainWaiter = $0 }
        deadline.cancel()
    }

    var savedDraft: String? {
        guard wasRequested else { return nil }
        if finished { return (text.isEmpty ? "[未有辨識到語音。]" : text) + "\n" }
        return [text, "[Google: " + status + "]"].filter { !$0.isEmpty }.joined(separator: "\n\n") + "\n"
    }
}
