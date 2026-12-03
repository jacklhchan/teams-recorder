@preconcurrency import AVFoundation
import Foundation

struct TranscriptReviewAlignedWord: Codable, Equatable, Sendable {
    let text: String
    let start: Double
    let end: Double
}
struct TranscriptReviewAlignedIssue: Equatable, Sendable {
    let sourceID: Int
    let quote: String
    let start: Double
    let end: Double
}
protocol TranscriptReviewAligning: Sendable {
    func align(audio: URL, sources: [TranscriptReviewSource], issues: [TranscriptReviewIssue]) async throws -> [TranscriptReviewAlignedIssue]
}

enum TranscriptReviewAlignmentMapping {
    static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }
    static func map(sourceGroup: [TranscriptReviewSource], words: [TranscriptReviewAlignedWord],
                    issues: [TranscriptReviewIssue], clipStart: Double, clipEnd: Double) throws -> [TranscriptReviewAlignedIssue] {
        let ordered = sourceGroup.sorted { $0.location < $1.location }
        guard clipStart.isFinite, clipEnd.isFinite, clipEnd > clipStart, clipEnd - clipStart <= 120,
              !words.isEmpty, words.count <= 20_000,
              words.contains(where: { $0.start >= 0 && $0.end > $0.start && $0.end <= clipEnd - clipStart + 0.05 }),
              normalized(ordered.map(\.text).joined()) == words.map({ normalized($0.text) }).joined() else {
            throw TranscriptReviewError.alignmentInvalid
        }
        var previousStart = 0.0
        var cursor = 0
        var spans: [(Range<Int>, TranscriptReviewAlignedWord)] = []
        for word in words {
            guard word.start.isFinite, word.end.isFinite, word.start >= previousStart,
                  word.end >= word.start else {
                throw TranscriptReviewError.alignmentInvalid
            }
            let length = normalized(word.text).count
            spans.append((cursor..<(cursor + length), word)); cursor += length; previousStart = word.start
        }
        var results: [TranscriptReviewAlignedIssue] = []
        for issue in issues {
            guard let index = ordered.firstIndex(where: { $0.id == issue.sourceID }),
                  let literal = TranscriptReviewSource.uniqueRange(of: issue.quote, in: ordered[index].text),
                  let range = Range(literal, in: ordered[index].text) else { continue }
            let lower = ordered.prefix(index).reduce(0) { $0 + normalized($1.text).count }
                + normalized(String(ordered[index].text[..<range.lowerBound])).count
            let upper = lower + normalized(issue.quote).count
            guard upper > lower else { continue }
            let matching = spans.filter { $0.0.lowerBound < upper && $0.0.upperBound > lower }
            guard let first = matching.first?.1, let last = matching.last?.1,
                  last.end > first.start, last.end - first.start <= 120,
                  matching.allSatisfy({ $0.1.end <= clipEnd - clipStart + 0.05 }) else { continue }
            results.append(.init(sourceID: issue.sourceID, quote: issue.quote,
                                 start: clipStart + first.start, end: min(clipEnd, clipStart + last.end)))
        }
        return results
    }
}

/// Uses the existing local oMLX MLX runtime as an isolated GPU worker. There
/// is no server, shell evaluation, transcript logging, or network inference.
struct QwenTranscriptReviewAligner: TranscriptReviewAligning {
    static let modelName = "Qwen3-ForcedAligner-0.6B-bf16"
    let scriptURL: URL?
    let runtime: RecorderSpeechRuntime
    let language: @MainActor @Sendable () throws -> MeetingLanguage
    init(scriptURL: URL? = Bundle.main.url(forResource: "qwen_forced_aligner", withExtension: "py"),
         runtime: RecorderSpeechRuntime = .init(), language: @escaping @MainActor @Sendable () throws -> MeetingLanguage = { .cantonese }) {
        self.language = language
        self.scriptURL = scriptURL
        self.runtime = runtime
    }
    func align(audio: URL, sources: [TranscriptReviewSource], issues: [TranscriptReviewIssue]) async throws -> [TranscriptReviewAlignedIssue] {
        guard let scriptURL, FileManager.default.isReadableFile(atPath: scriptURL.path),
              let installation = runtime.alignment(support: AppPaths.live.appSupportDirectory) else {
            throw TranscriptReviewError.alignmentUnavailable
        }
        struct Job: Encodable { let sourceID: Int; let audioPath: String; let sampleRate: Double; let text: String }
        struct Input: Encodable { let modelPath: String; let language: String; let jobs: [Job] }
        struct Output: Decodable {
            struct Source: Decodable { let sourceID: Int; let words: [TranscriptReviewAlignedWord] }
            let device: String
            let sources: [Source]
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-align-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let wanted = Set(issues.map(\.sourceID))
        let timed = sources.filter { $0.start != nil && $0.end != nil }
        let groups = Dictionary(grouping: timed) { "\($0.start!)|\($0.end!)" }.values
            .filter { $0.contains(where: { wanted.contains($0.id) }) }
            .sorted { ($0.first?.start ?? 0) < ($1.first?.start ?? 0) }
        guard groups.count <= 60 else { throw TranscriptReviewError.tooLarge }
        var jobs: [Job] = []
        for group in groups {
            try Task.checkCancellation()
            let ordered = group.sorted { $0.location < $1.location }
            guard let first = ordered.first, let start = first.start, let end = first.end else { continue }
            let range = try TranscriptReviewAudioRange.validated(start: start, end: end, duration: end)
            let clip = folder.appendingPathComponent("\(first.id).m4a")
            try await TranscriptReviewClipTranscriber.export(source: audio, output: clip, range: range)
            let pcm = folder.appendingPathComponent("\(first.id).f32")
            let rate = try await Task.detached(priority: .utility) { try Self.writePCM(clip: clip, output: pcm) }.value
            jobs.append(.init(sourceID: first.id, audioPath: pcm.path, sampleRate: rate, text: ordered.map(\.text).joined()))
        }
        if jobs.isEmpty { return [] }
        let input = folder.appendingPathComponent("input.json"), output = folder.appendingPathComponent("output.json")
        let spokenLanguage = try await language()
        try JSONEncoder().encode(Input(modelPath: installation.model.path, language: spokenLanguage.rawValue, jobs: jobs)).write(to: input, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let runner = AlignmentProcess()
        try await withTaskCancellationHandler(operation: {
            try await Task.detached(priority: .utility) {
                try runner.run(python: installation.python.path, script: scriptURL, input: input, output: output, packages: installation.packages?.path,
                               timeout: min(900, 90 + Double(jobs.count) * 30))
            }.value
            try Task.checkCancellation()
        }, onCancel: { runner.cancel() })
        let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max
        guard size > 0, size <= 8 * 1_024 * 1_024 else { throw TranscriptReviewError.alignmentInvalid }
        let result = try JSONDecoder().decode(Output.self, from: Data(contentsOf: output))
        guard result.device == "gpu", result.sources.count == jobs.count,
              Set(result.sources.map(\.sourceID)).count == result.sources.count else { throw TranscriptReviewError.alignmentInvalid }
        var aligned: [TranscriptReviewAlignedIssue] = []
        for group in groups {
            guard let first = group.sorted(by: { $0.location < $1.location }).first,
                  let start = first.start, let end = first.end,
                  let words = result.sources.first(where: { $0.sourceID == first.id })?.words else {
                throw TranscriptReviewError.alignmentInvalid
            }
            aligned += try TranscriptReviewAlignmentMapping.map(sourceGroup: group, words: words, issues: issues, clipStart: start, clipEnd: end)
        }
        return aligned
    }

    private static func writePCM(clip: URL, output: URL) throws -> Double {
        let file = try AVAudioFile(forReading: clip)
        let format = file.processingFormat
        guard file.length > 0, file.length <= 24_000_000, format.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TranscriptReviewError.alignmentInvalid
        }
        try file.read(into: buffer)
        guard let channels = buffer.floatChannelData else { throw TranscriptReviewError.alignmentInvalid }
        var mono = [Float](repeating: 0, count: Int(buffer.frameLength))
        for channel in 0..<Int(format.channelCount) {
            for frame in mono.indices { mono[frame] += channels[channel][frame] / Float(format.channelCount) }
        }
        try mono.withUnsafeBytes { try Data($0).write(to: output, options: .atomic) }
        return format.sampleRate
    }
}

private final class AlignmentProcess: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if process.isRunning { process.terminate() }
    }
    func run(python: String, script: URL, input: URL, output: URL, packages: String?, timeout: Double) throws {
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", script.path, input.path, output.path]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1", "HF_HUB_OFFLINE": "1",
                               "TRANSFORMERS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false"]
        if let packages { process.environment?["PYTHONPATH"] = packages }
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        do { try process.run(); lock.unlock() } catch { lock.unlock(); throw TranscriptReviewError.alignmentUnavailable }
        let timer = DispatchWorkItem { [weak self] in self?.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        process.waitUntilExit(); timer.cancel()
        lock.lock(); let stopped = cancelled; lock.unlock()
        if stopped { throw CancellationError() }
        guard process.terminationStatus == 0 else { throw TranscriptReviewError.alignmentUnavailable }
    }
}
