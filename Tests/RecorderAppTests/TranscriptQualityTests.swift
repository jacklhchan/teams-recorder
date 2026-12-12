import Foundation
import XCTest
@testable import RecorderApp

final class TranscriptQualityTests: XCTestCase {
    func testWarningsRetainEvidenceAndUseRecordingTime() throws {
        let segment = ProviderTranscriptionSegment(text: "請訂閱頻道", start: 2, end: 5,
            noSpeechProbability: 0.95, averageLogProbability: -2, compressionRatio: 4)
        let chunk = TranscriptQualityChecker.check(text: segment.text, segments: [segment],
            chunkIndex: 2, start: 120, duration: 30)
        XCTAssertEqual(chunk.segments, [segment])
        XCTAssertEqual(chunk.warnings.map(\.reason), [.possibleSilence, .lowConfidence, .highCompression])
        XCTAssertEqual(chunk.warnings.first?.start, 122)
        XCTAssertEqual(chunk.warnings.first?.end, 125)
        XCTAssertEqual(chunk.text, segment.text)
    }

    func testMissingMetricsAreUnavailableAndNormalCantoneseIsPreserved() throws {
        let text = "唔係唔係唔係，我係話下星期再 review 個 proposal。"
        let chunk = TranscriptQualityChecker.check(text: text, segments: [], chunkIndex: 1, start: 0, duration: 30)
        XCTAssertTrue(chunk.warnings.isEmpty)
        XCTAssertEqual(chunk.text, text)
        XCTAssertEqual(chunk.segmentsWithConfidence, 0)
    }

    func testStrongLoopIsAdvisoryAndDoesNotChangeText() {
        let text = String(repeating: "多謝大家收睇。", count: 8)
        let chunk = TranscriptQualityChecker.check(text: text, segments: [], chunkIndex: 1, start: 60, duration: 30)
        XCTAssertEqual(chunk.warnings.map(\.reason), [.repetition])
        XCTAssertEqual(chunk.text, text)
        XCTAssertEqual(chunk.warnings.first?.start, 60)
    }

    func testLoopWarningShowsTheSuspiciousTextAfterALongNormalIntroduction() {
        let introduction = (0..<100).map { "議題\($0)已處理。" }.joined()
        let text = introduction + String(repeating: "多謝大家收睇。", count: 8)
        let chunk = TranscriptQualityChecker.check(text: text, segments: [], chunkIndex: 1, start: 0, duration: 120)
        XCTAssertTrue(chunk.warnings.first?.excerpt.contains("多謝大家收睇。多謝大家收睇。") == true)
    }

    func testInvalidMetricsAndTimesDoNotProduceFalseEvidence() {
        let segment = ProviderTranscriptionSegment(text: "正常內容", start: -10, end: 999,
            noSpeechProbability: 99, averageLogProbability: 2, compressionRatio: -1)
        let chunk = TranscriptQualityChecker.check(text: segment.text, segments: [segment], chunkIndex: 1, start: 10, duration: 30)
        XCTAssertTrue(chunk.warnings.isEmpty)
        XCTAssertEqual(chunk.segmentsWithConfidence, 0)
    }

    func testReportLoaderRejectsSymlinkAndOversizedManifest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("target.json")
        try Data("{}".utf8).write(to: target)
        let manifest = folder.appendingPathComponent("transcription.json")
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: target)
        XCTAssertNil(TranscriptQualityReport.load(from: folder))
        try FileManager.default.removeItem(at: manifest)
        XCTAssertTrue(FileManager.default.createFile(atPath: manifest.path, contents: nil))
        let file = try FileHandle(forWritingTo: manifest)
        try file.truncate(atOffset: 33 * 1_024 * 1_024)
        try file.close()
        XCTAssertNil(TranscriptQualityReport.load(from: folder))
    }

    func testEnglishLoopAndWhitespaceOnlyText() {
        let english = String(repeating: "thank you ", count: 8)
        XCTAssertEqual(TranscriptQualityChecker.check(text: english, segments: [], chunkIndex: 1, start: 0, duration: 20).warnings.first?.reason, .repetition)
        XCTAssertTrue(TranscriptQualityChecker.check(text: String(repeating: " ", count: 100_000), segments: [], chunkIndex: 1, start: 0, duration: 20).warnings.isEmpty)
    }

    func testReportBindingDetectsEditedTranscriptAndLoadsOldManifest() throws {
        let report = TranscriptQualityReport(chunks: [], finalText: "原文")
        XCTAssertTrue(report.matches("原文"))
        XCTAssertFalse(report.matches("修改"))
        let old = #"{"schemaVersion":1,"createdAt":"2026-09-16T00:00:00Z","model":"test","language":"yue","chunkCount":1,"responseFormats":["json"]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertNil(try decoder.decode(TranscriptionPublicationManifest.self, from: Data(old.utf8)).quality)
    }
}
