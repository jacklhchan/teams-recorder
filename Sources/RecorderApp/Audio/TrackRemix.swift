import AVFoundation
import Foundation

enum TrackRemix {
    static func export(folder: URL, to destination: URL, teams: Float, microphone: Float) throws {
        let source = folder.appendingPathComponent("speech-tracks.caf")
        var info = stat()
        guard lstat(source.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, destination.pathExtension.lowercased() == "m4a" else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        guard input.length > 0, format.channelCount == 2, format.sampleRate == 48_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384),
              let channels = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        let tmp = destination.deletingLastPathComponent().appendingPathComponent(".remix-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let writer = try AACMixedAudioWriter(url: tmp)
        while input.framePosition < input.length {
            try Task.checkCancellation()
            let frame = input.framePosition
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let mono = (0..<Int(buffer.frameLength)).map { i -> Float in
                let value = channels[0][i] * teams + channels[1][i] * microphone
                return max(-1, min(1, value))
            }
            try writer.write(.init(startFrame: frame, left: mono, right: mono))
        }
        try writer.close()
        guard try AVAudioFile(forReading: tmp).length > 0 else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.moveItem(at: tmp, to: destination)
    }
}
