import Accelerate
@preconcurrency import AVFoundation
import Darwin
import Foundation

enum PostCallSpeakerMode: String, CaseIterable, Sendable {
    case balanced, fast, lightweight
    static let preference = "postCallSpeakerMode"
    static var selected: Self {
        UserDefaults.standard.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .balanced
    }
    var title: String { rawValue.capitalized }
    var detail: String {
        switch self {
        case .balanced: "Core ML · 較低記憶體用量"
        case .fast: "Apple GPU + Core ML · 優先處理速度"
        case .lightweight: "CAM++ · 逐段辨識，短句可能未能分配講者"
        }
    }
}

struct SpeakerRegions: Sendable {
    struct Region: Sendable {
        let start, end: Double
        let speaker: Int
    }
    let regions: [Region]

    init(_ values: [[Double]], duration: Double) throws {
        var previous = 0.0
        regions = try values.map { row in
            guard row.count == 3, row[0] >= previous, row[1] > row[0], row[1] <= duration + 1,
                  (1...32).contains(row[2]), row[2].rounded() == row[2] else {
                throw LocalSpeakerAnalysis.Failure.invalid
            }
            previous = row[1]
            return Region(start: row[0], end: row[1], speaker: Int(row[2]))
        }
    }

    func speaker(start: Double, end: Double) -> Int? {
        guard end > start else { return nil }
        var low = 0, high = regions.count
        while low < high {
            let mid = (low + high) / 2
            if regions[mid].end <= start { low = mid + 1 } else { high = mid }
        }
        var overlap = [Int: Double]()
        for r in regions[low...] {
            if r.start >= end { break }
            overlap[r.speaker, default: 0] += min(end, r.end) - max(start, r.start)
        }
        guard let top = overlap.max(by: { $0.value < $1.value }), top.value >= (end - start) * 0.5,
              !overlap.contains(where: { $0.key != top.key && abs($0.value - top.value) < 1e-8 }) else { return nil }
        return top.key
    }
}

/// A 20 ms power envelope only. Do not retain samples or infer the owner's name.
struct PostCallMicTrack: Sendable {
    struct Level: Sendable {
        let remote, mic: Float
    }
    let levels: [Level]

    func isMic(start: Double, end: Double) -> Bool {
        // Use the same midpoint convention as the 20 ms reference windows.
        let first = max(0, Int((start * 50).rounded(.toNearestOrEven)))
        let last = min(levels.count, Int((end * 50).rounded(.toNearestOrEven)))
        guard last - first >= 10 else { return false }
        var loud = 0, left: Double = 0, right: Double = 0
        for frame in levels[first..<last] {
            left += Double(frame.remote)
            right += Double(frame.mic)
            if frame.mic >= 0.0001 { loud += 1 }
        }
        // Require 200 ms above -40 dBFS and 15 dB dominance over the Teams channel.
        return loud >= 10 && right >= 31.6227766 * left
    }

    static func read(folder: URL, duration: Double) throws -> Self? {
        let fd = open(folder.appendingPathComponent("speech-tracks.caf").path,
                      O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid() else { return nil }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: "/dev/fd/\(fd)"))
        let format = file.processingFormat
        guard format.sampleRate == 48_000, format.channelCount == 2,
              abs(Double(file.length) / 48_000 - duration) <= 0.25,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000),
              let channels = buffer.floatChannelData else { return nil }
        var levels = [Level]()
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let n = min(48_000, Int(file.length - file.framePosition))
            try file.read(into: buffer, frameCount: AVAudioFrameCount(n))
            guard buffer.frameLength == n else { return nil }
            for i in stride(from: 0, to: n - 959, by: 960) {
                func power(_ channel: Int) -> Float {
                    var value: Float = 0
                    vDSP_measqv(channels[channel].advanced(by: i), 1, &value, 960)
                    return value
                }
                levels.append(Level(remote: power(0), mic: power(1)))
            }
        }
        return Self(levels: levels)
    }
}

struct LocalSpeakerAnalysis: Sendable {
    enum Failure: Error { case unavailable, invalid, timedOut }
    var mode: PostCallSpeakerMode = .selected
    var root = AppPaths.live.appSupportDirectory.appendingPathComponent("Post-call Speakers 1")
    var helper = Bundle.main.url(forResource: "postcall_diarize", withExtension: "py")
    var timeout: Duration?
    var available: Bool {
        helper != nil && FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("python/bin/python3.12").path)
    }

    func analyze(audio: URL, duration: Double,
                 progress: @Sendable (String) -> Void) async throws -> SpeakerRegions {
        guard mode != .lightweight, let helper, available else { throw Failure.unavailable }
        let reader = try await CodexPostCallTranscriber.MonoReader.make(audio, seconds: 90)
        defer { reader.reader.cancelReading() }
        let input = Pipe(), output = Pipe()
        let readFD = output.fileHandleForReading.fileDescriptor
        let writeFD = input.fileHandleForWriting.fileDescriptor
        guard fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writeFD, F_SETFL, O_NONBLOCK) == 0, fcntl(readFD, F_SETFL, O_NONBLOCK) == 0
        else { throw Failure.unavailable }
        try Task.checkCancellation()
        let worker = try OwnedCaptionWorker(executable: root.appendingPathComponent("python/bin/python3.12"),
            arguments: ["-I", "-B", helper.path, root.path, mode.rawValue], input: input, output: output)
        defer {
            worker.stop(immediately: true)
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        let deadline = ContinuousClock.now.advanced(by: timeout ?? .seconds(120 + duration * 0.4))
        var samples = 0
        while let chunk = try reader.next() {
            var index = 44
            samples += (chunk.wav.count - index) / 2
            while index < chunk.wav.count {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.timedOut }
                let count = chunk.wav.withUnsafeBytes { raw in
                    Darwin.write(writeFD, raw.baseAddress!.advanced(by: index), min(65536, raw.count - index))
                }
                if count > 0 { index += count }
                else if count < 0 && (errno == EAGAIN || errno == EINTR) {
                    try await Task.sleep(for: .milliseconds(2))
                } else { throw Failure.unavailable }
            }
        }
        try input.fileHandleForWriting.close()
        var stream = CodexAudioSession.Transport(readFD: readFD, writeFD: -1, deadline: deadline)
        while true {
            let event = try await stream.next()
            if let step = event["step"] as? String, let n = event["percent"] as? Int, (0...100).contains(n) {
                let phase = step == "segmentation" ? "分辨發言時段" : "比對講者"
                progress("\(mode.title) · \(phase) \(n)%")
                continue
            }
            guard event["samples"] as? Int == samples, let values = event["regions"] as? [[Double]]
            else { throw Failure.invalid }
            return try SpeakerRegions(values, duration: duration)
        }
    }
}
