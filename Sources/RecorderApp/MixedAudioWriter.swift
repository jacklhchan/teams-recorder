@preconcurrency import AVFoundation
import Foundation

protocol MixedAudioWriting: AnyObject {
    func write(_ block: MixedAudioBlock) throws
    func close() throws
}

typealias MixedAudioWriterFactory = (URL) throws -> MixedAudioWriting

enum AACMixedAudioWriterError: Error, Equatable {
    case invalidBitRate(Int)
    case closed
    case emptyBlock
    case mismatchedChannelFrameCounts(left: Int, right: Int)
    case bufferAllocationFailed
}

struct AACMixedAudioWriterSettings: Equatable {
    let bitRate: Int
    let sampleRate: Double
    let channelCount: AVAudioChannelCount

    // Kept observable so tests can verify the exact settings handed to AVAudioFile.
    var avFoundationSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: bitRate
        ]
    }
}

final class AACMixedAudioWriter: MixedAudioWriting {
    private let format: AVAudioFormat
    private var file: AVAudioFile?

    convenience init(url: URL, bitRate: Int = 192_000) throws {
        try self.init(url: url, settings: Self.outputSettings(bitRate: bitRate).avFoundationSettings)
    }

    /// CAF with fixed-size IMA4 packets stays decodable from the packets already
    /// written if the process terminates before AVAudioFile closes the container.
    static func safetyWriter(url: URL) throws -> AACMixedAudioWriter {
        try .init(url: url, settings: [AVFormatIDKey: kAudioFormatAppleIMA4,
                                       AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2])
    }

    private init(url: URL, settings: [String: Any]) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ) else {
            throw RecordingEngineError.unsupportedFormat
        }
        self.format = format
        self.file = try AVAudioFile(
            forWriting: url,
            settings: settings
        )
    }

    static func outputSettings(
        bitRate: Int = 192_000
    ) throws -> AACMixedAudioWriterSettings {
        guard bitRate > 0 else {
            throw AACMixedAudioWriterError.invalidBitRate(bitRate)
        }
        return AACMixedAudioWriterSettings(
            bitRate: bitRate,
            sampleRate: 48_000,
            channelCount: 2
        )
    }

    func write(_ block: MixedAudioBlock) throws {
        guard let file else {
            throw AACMixedAudioWriterError.closed
        }
        guard !block.left.isEmpty else {
            throw AACMixedAudioWriterError.emptyBlock
        }
        guard block.left.count == block.right.count else {
            throw AACMixedAudioWriterError.mismatchedChannelFrameCounts(
                left: block.left.count,
                right: block.right.count
            )
        }
        guard let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(block.left.count)
              ),
              let channels = buffer.floatChannelData else {
            throw AACMixedAudioWriterError.bufferAllocationFailed
        }
        buffer.frameLength = AVAudioFrameCount(block.left.count)
        for index in block.left.indices {
            channels[0][index] = block.left[index]
            channels[1][index] = block.right[index]
        }
        try file.write(from: buffer)
    }

    func close() throws {
        file = nil
    }
}
