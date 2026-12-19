import Darwin
import Foundation

/// Per-transcription state. Centres live in memory only, never in the transcript or the Dot outbox.
struct PostCallSpeakers: Sendable {
    var root = AppPaths.live.appSupportDirectory.appendingPathComponent("Live Speech 1")
    var helper = Bundle.main.url(forResource: "remote_speakers", withExtension: "py")
    private var centres: [[Double]] = []

    mutating func identify(_ turns: [AstraTurn], wav: Data) async throws -> [Int?] {
        let unknown = [Int?](repeating: nil, count: turns.count)
        guard let helper, turns.contains(where: { $0.endMs - $0.startMs >= 600 }) else { return unknown }
        let python = root.appendingPathComponent("python/bin/python3")
        let model = root.appendingPathComponent("model/remote-speaker-campplus.onnx")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: model.path) else { return unknown }
        do {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = python
            process.arguments = ["-I", "-B", helper.path, "--postcall", model.path]
            process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "OPENBLAS_NUM_THREADS": "1"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let readFD = output.fileHandleForReading.fileDescriptor
            let writeFD = input.fileHandleForWriting.fileDescriptor
            guard fcntl(readFD, F_SETFL, O_NONBLOCK) == 0, fcntl(writeFD, F_SETFL, O_NONBLOCK) == 0,
                  fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0 else { return unknown }
            try Task.checkCancellation()
            try process.run()
            defer {
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            }
            var stream = CodexAudioSession.Transport(readFD: readFD, writeFD: writeFD,
                                                      deadline: .now.advanced(by: .seconds(30)))
            try stream.enqueue(["pcm": wav.dropFirst(44).base64EncodedString(),
                                "turns": turns.map { [$0.startMs, $0.endMs] }, "centres": centres])
            let reply = try await stream.next()
            struct Result: Decodable { let speakers: [Int?]; let centres: [[Double]] }
            let result = try JSONDecoder().decode(Result.self, from: JSONSerialization.data(withJSONObject: reply))
            guard result.speakers.count == turns.count, result.centres.count <= 32,
                  result.centres.count >= centres.count,
                  result.centres.allSatisfy({ !$0.isEmpty && $0.count <= 1024 && $0.allSatisfy(\.isFinite) }),
                  result.speakers.compactMap({ $0 }).allSatisfy({ $0 > 0 && $0 <= result.centres.count }) else { return unknown }
            centres = result.centres
            return result.speakers
        } catch {
            try Task.checkCancellation()
            // Never lose a successfully transcribed block if the optional offline model is unavailable.
            return unknown
        }
    }
}
