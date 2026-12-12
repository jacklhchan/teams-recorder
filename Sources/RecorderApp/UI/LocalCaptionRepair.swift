import AVFoundation
import Darwin
import Foundation

/// One bounded pass over the isolated post-mute tracks. This runs before the
/// editable transcript is created and never sends audio to a provider.
enum LocalCaptionRepair {
    struct Piece {
        let first: Int
        let count: Int
        let source: CaptionSessionClock.Gap
    }
    struct Batch {
        var pcm = Data()
        var pieces = [Piece]()
    }
    enum Failure: Error { case invalid, unavailable }

    static func read(_ gaps: [CaptionSessionClock.Gap], in session: RecordingPendingSession) throws -> Batch {
        guard !gaps.isEmpty, gaps.count <= 32,
              gaps.reduce(0, { $0 + $1.end - $1.start }) <= 120 * 48_000 else { throw Failure.unavailable }
        let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
        try store.validateRetainedSession(session)
        let fd = openat(session.fileDescriptor, "speech-tracks.caf", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid() else { throw Failure.invalid }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: "/dev/fd/\(fd)"))
        let format = file.processingFormat
        guard format.channelCount == 2, format.sampleRate == 48_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000),
              let channels = buffer.floatChannelData else { throw Failure.invalid }
        var output = Batch()
        for gap in gaps {
            guard gap.start >= 0, gap.start < gap.end, gap.end <= file.length else { throw Failure.invalid }
            if !output.pieces.isEmpty { output.pcm.append(Data(count: 16_000 * 4)) }
            let offset = output.pcm.count / 4
            var encoder = CaptionPCMEncoder()
            file.framePosition = Int64(gap.start)
            var frame = gap.start
            while frame < gap.end {
                try Task.checkCancellation()
                let length = min(48_000, gap.end - frame)
                try file.read(into: buffer, frameCount: AVAudioFrameCount(length))
                guard buffer.frameLength == length else { throw Failure.invalid }
                func samples(_ channel: Int, start: Int) -> [Float] {
                    var values = Array(UnsafeBufferPointer(start: channels[channel], count: length))
                    // Each channel has its own committed frontier. Never replay a
                    // finalized utterance when only the other channel stalled.
                    if start > frame {
                        let n = min(length, start - frame)
                        values.replaceSubrange(0..<n, with: repeatElement(Float(0), count: n))
                    }
                    return values
                }
                let block = CaptionAudioBlock(microphone: samples(1, start: gap.mic), system: samples(0, start: gap.remote))
                output.pcm.append(encoder.encode(block))
                frame += length
            }
            output.pieces.append(Piece(first: offset, count: output.pcm.count / 4 - offset, source: gap))
        }
        return output
    }

    private struct Event: Decodable {
        let error: String?
        let finished: Bool?
        let keepCommitted: Int?
        let appendedCommitted: [CaptionUtterance]?
    }

    static func recognize(_ batch: Batch, python: URL, arguments: [String]) async throws -> [CaptionTimeline.Cue] {
        let input = Pipe(), output = Pipe()
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Failure.unavailable }
        let worker = try OwnedCaptionWorker(executable: python, arguments: arguments, input: input, output: output)
        defer { worker.stop(immediately: true) }
        let timeout = Task.detached {
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            worker.stop(immediately: true)
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            let write = Task.detached(priority: .utility) {
                defer { try? writer.close() }
                try writer.write(contentsOf: batch.pcm)
            }
            var rows = [CaptionUtterance]()
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                let event = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                if event.error != nil { throw Failure.invalid }
                if let keep = event.keepCommitted, let appended = event.appendedCommitted {
                    guard keep >= 0 && keep <= rows.count else { throw Failure.invalid }
                    rows.replaceSubrange(keep..., with: appended)
                }
                if event.finished == true {
                    try await write.value
                    return try rows.map { row in
                        guard let sample = row.id.split(separator: ":").first.flatMap({ Int($0) }),
                              let piece = batch.pieces.first(where: { ($0.first..<($0.first + $0.count)).contains(sample) })
                        else { throw Failure.invalid }
                        let seconds = Double(piece.source.start) / 48_000 + Double(sample - piece.first) / 16_000
                        return CaptionTimeline.Cue(seconds: seconds, speaker: row.speaker, text: row.text)
                    }
                }
            }
            throw Failure.invalid
        } onCancel: {
            worker.stop(immediately: true)
        }
    }
}
