import AVFoundation
import XCTest
@testable import RecorderApp
final class SyntheticModesQA: XCTestCase {
    @MainActor func testDemo() async throws {
        guard let source = ProcessInfo.processInfo.environment["SYNTHETIC_DEMO"] else { throw XCTSkip() }
        let audio = URL(fileURLWithPath:source)
        let helpers = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts").path
        let format = AVAudioFormat(standardFormatWithSampleRate:48000, channels:2)!
        let input = try AVAudioFile(forReading:audio)
        let src = AVAudioPCMBuffer(pcmFormat:input.processingFormat, frameCapacity:AVAudioFrameCount(input.length))!
        try input.read(into:src)
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:3 * src.frameLength)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            let mic = (Int(5.7*48000)...Int(10.8*48000)).contains(i)
            buffer.floatChannelData![0][i] = mic ? 0 : src.floatChannelData![0][i/3]
            buffer.floatChannelData![1][i] = mic ? src.floatChannelData![0][i/3] : 0
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let slow = root.appendingPathComponent("stall.py")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories:true)
        try "import time; time.sleep(30)".write(to: slow, atomically:true, encoding:.utf8)
        for cancel in [false, true] {
            let worker = LocalSpeakerAnalysis(mode:.balanced, helper:slow, timeout: .milliseconds(cancel ? 30000 : 300))
            let started = Date()
            let task = Task { try await worker.analyze(audio:audio, duration:17.8) { _ in } }
            if cancel {
                try await Task.sleep(for: .milliseconds(200))
                task.cancel()
            }
            do { _ = try await task.value; XCTFail("Expected interruption") }
            catch is CancellationError { XCTAssertTrue(cancel) }
            catch LocalSpeakerAnalysis.Failure.timedOut { XCTAssertFalse(cancel) }
            catch CodexAudioSession.Failure.timedOut { XCTAssertFalse(cancel) }
            XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        }
        for mode in PostCallSpeakerMode.allCases {
            let folder = root.appendingPathComponent(mode.rawValue)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            try "untouched".write(to:folder.appendingPathComponent("Live Transcript.txt"),atomically:true,encoding:.utf8)
            do {
                let file = try AVAudioFile(forWriting:folder.appendingPathComponent("speech-tracks.caf"),settings:format.settings)
                try file.write(from:buffer)
            }
            var service = CodexPostCallTranscriber(publisher: .init(), admission: AlwaysAllowThirdPartyProcessing.shared)
            service.analysis.mode = mode
            service.analysis.helper = URL(fileURLWithPath:helpers).appendingPathComponent("postcall_diarize.py")
            service.speakerTracker.helper = URL(fileURLWithPath:helpers).appendingPathComponent("remote_speakers.py")
            service.recognize = { _,_ in
                [(0,1760),(1920,4560),(5760,8440),(8640,10680),(11840,12360),(12480,16560)].map { AstraTurn(startMs:$0.0,endMs:$0.1,text:"synthetic \($0.0)") }
            }
            let instant = Date()
            let report = try await service.run(audio:audio,folder:folder,options:.init(language:.cantonese,engine:.codex)) { progress in
                if case .status(let msg,_) = progress {
                    FileHandle.standardError.write(Data("QA418 \(msg)\n".utf8))
                    XCTAssertFalse(msg.contains("已改用"))
                }
            }
            let text = try String(contentsOf:report.transcriptURL,encoding:.utf8)
            XCTAssertTrue(try TeamsPostMeetingTranscriptSource.originalAstra(in:folder)?.text == text)
            let quality = try XCTUnwrap(TranscriptQualityReport.load(from:folder))
            let tl = PlaybackTimeline.make(sidecar:nil,quality:quality,text:text,duration:0)
            let mic = tl.rows.filter { $0.speaker == "Mic" }.count
            print("SUMMARY418",mode.rawValue,Date().timeIntervalSince(instant),tl.rows.count,mic,SpeakerLine.names(text).count)
            XCTAssertEqual(tl.rows.count,6)
            XCTAssertEqual(quality.chunks.count,1)
            XCTAssertEqual(mic, 2)
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("Live Transcript.txt"), encoding:.utf8), "untouched")
        }
    }
}
