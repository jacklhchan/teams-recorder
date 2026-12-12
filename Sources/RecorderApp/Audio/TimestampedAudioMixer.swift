import Foundation

enum TimestampedAudioMixerError: Error, Equatable {
    case unsupportedSampleRate(Int)
}

struct TimestampedAudioMixer {
    var captionStartFrame: Int64?
    var splitAudio: ((MixedAudioBlock) -> Void)?
    var subtitleAudio: ((CaptionAudioBlock) -> Void)?
    var isMicrophoneMuted = false
    // Covers both channels of the system contribution actually emitted, before
    // mic mixing. A raw input meter can keep moving while frames are discarded.
    private(set) var emittedSystemSignal = false
    private(set) var lateFrameCount = 0
    private(set) var isSystemSourceConnected = true
    private(set) var isMicrophoneSourceConnected = true
    /// Downstream engines must compare block start frames with prior end frames and report gaps.
    /// A discontinuity must not be treated as continuous elapsed recording duration.
    private(set) var timelineDiscontinuityCount = 0

    private let blockFrames: Int
    private let maximumPendingFrames: Int
    private var nextOutputFrame: Int64?
    private var highestKnownEnd: [AudioSourceKind: Int64] = [:]
    private var systemSamples = PendingSamples()
    private var microphoneSamples = PendingSamples()

    var pendingFrameCount: Int {
        systemSamples.count + microphoneSamples.count
    }

    init(
        sampleRate: Int,
        blockFrames: Int,
        maximumPendingFrames: Int? = nil
    ) throws {
        guard sampleRate == 48_000 else {
            throw TimestampedAudioMixerError.unsupportedSampleRate(sampleRate)
        }
        precondition(blockFrames > 0)

        self.blockFrames = blockFrames
        self.maximumPendingFrames = max(
            blockFrames,
            maximumPendingFrames ?? sampleRate * 2
        )
    }

    /// A separately mixed opening prefix already owns all frames before this boundary.
    mutating func resumeAtFrame(_ frame: Int64) { nextOutputFrame = frame }

    mutating func setSystemSourceConnected(_ isConnected: Bool) {
        guard isSystemSourceConnected != isConnected else {
            return
        }

        isSystemSourceConnected = isConnected
        highestKnownEnd[.system] = nil
        systemSamples = PendingSamples()
    }

    mutating func setMicrophoneSourceConnected(_ isConnected: Bool) {
        guard isMicrophoneSourceConnected != isConnected else {
            return
        }

        isMicrophoneSourceConnected = isConnected
        highestKnownEnd[.microphone] = nil
        microphoneSamples = PendingSamples()
    }

    mutating func push(_ block: AudioFrameBlock) -> [MixedAudioBlock] {
        emittedSystemSignal = false
        guard block.frameCount > 0 else {
            return []
        }
        guard (block.source != .system || isSystemSourceConnected),
              (block.source != .microphone || isMicrophoneSourceConnected) else {
            return []
        }

        if nextOutputFrame == nil {
            nextOutputFrame = block.startFrame
        }
        guard let outputFrame = nextOutputFrame else {
            return []
        }

        let endFrame = block.startFrame + Int64(block.frameCount)
        highestKnownEnd[block.source] = max(highestKnownEnd[block.source] ?? 0, endFrame)

        let first = min(endFrame, max(outputFrame, block.startFrame))
        lateFrameCount += Int(first - block.startFrame)
        if first < endFrame {
            let span = SampleSpan(range: first..<endFrame, origin: block.startFrame,
                                  block: block.source == .microphone && isMicrophoneMuted ? nil : block)
            switch block.source {
            case .system: systemSamples.insert(span)
            case .microphone: microphoneSamples.insert(span)
            }
        }

        return emitThroughKnownFrames() + emitToMaintainPendingLimit()
    }

    mutating func flushThrough(frame: Int64) -> [MixedAudioBlock] {
        emitContiguousSegments(through: frame, policy: .final)
    }

    private mutating func emitThroughKnownFrames() -> [MixedAudioBlock] {
        let knownEnd: Int64
        if isSystemSourceConnected && isMicrophoneSourceConnected {
            guard let systemEnd = highestKnownEnd[.system],
                  let microphoneEnd = highestKnownEnd[.microphone] else {
                return []
            }
            knownEnd = min(systemEnd, microphoneEnd)
        } else if isSystemSourceConnected, let systemEnd = highestKnownEnd[.system] {
            knownEnd = systemEnd
        } else if let microphoneEnd = highestKnownEnd[.microphone] {
            knownEnd = microphoneEnd
        } else {
            return []
        }

        return emitContiguousSegments(through: knownEnd, policy: .live)
    }

    private mutating func emitToMaintainPendingLimit() -> [MixedAudioBlock] {
        emitContiguousSegments(through: nil, policy: .pressure)
    }

    private mutating func emitContiguousSegments(
        through frame: Int64?,
        policy: EmissionPolicy
    ) -> [MixedAudioBlock] {
        var output: [MixedAudioBlock] = []

        while true {
            if policy == .pressure,
               pendingFrameCount <= maximumPendingFrames {
                break
            }
            guard let segment = nextContiguousSegment(before: frame) else {
                break
            }

            if policy == .live,
               segment.frameCount < blockFrames,
               earliestPendingFrame(
                   atOrAfter: segment.endFrame,
                   before: frame
               ) == nil {
                break
            }

            output.append(makeMixedBlock(
                startFrame: segment.startFrame,
                frameCount: segment.frameCount
            ))
            consumePendingSamples(through: segment.endFrame)
            nextOutputFrame = segment.endFrame
        }

        return output
    }

    private mutating func nextContiguousSegment(
        before frame: Int64?
    ) -> PendingSegment? {
        guard let outputFrame = nextOutputFrame,
              let earliestPendingFrame = earliestPendingFrame(
                  atOrAfter: outputFrame,
                  before: frame
              ) else {
            return nil
        }
        if earliestPendingFrame > outputFrame {
            nextOutputFrame = earliestPendingFrame
            timelineDiscontinuityCount += 1
        }
        guard let startFrame = nextOutputFrame else {
            return nil
        }

        let maximumEndFrame = min(
            frame ?? startFrame + Int64(blockFrames),
            startFrame + Int64(blockFrames)
        )
        var contiguousEndFrame = startFrame
        while contiguousEndFrame < maximumEndFrame {
            let end = max(systemSamples.endContaining(contiguousEndFrame),
                          microphoneSamples.endContaining(contiguousEndFrame))
            guard end > contiguousEndFrame else { break }
            contiguousEndFrame = min(end, maximumEndFrame)
        }
        guard contiguousEndFrame > startFrame else {
            return nil
        }

        return PendingSegment(
            startFrame: startFrame,
            frameCount: Int(contiguousEndFrame - startFrame)
        )
    }

    private func earliestPendingFrame(
        atOrAfter startFrame: Int64,
        before endFrame: Int64?
    ) -> Int64? {
        let earliest = [systemSamples.first(atOrAfter: startFrame),
                        microphoneSamples.first(atOrAfter: startFrame)].compactMap { $0 }.min()
        guard let earliest, endFrame.map({ earliest < $0 }) ?? true else { return nil }
        return earliest
    }

    private mutating func makeMixedBlock(
        startFrame: Int64,
        frameCount: Int
    ) -> MixedAudioBlock {
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(frameCount)
        right.reserveCapacity(frameCount)
        var micCaption = [Float]()
        var systemCaption = [Float]()
        if subtitleAudio != nil || splitAudio != nil {
            micCaption.reserveCapacity(frameCount)
            systemCaption.reserveCapacity(frameCount)
        }

        var systemIndex = 0, micIndex = 0
        for index in 0..<frameCount {
            let frame = startFrame + Int64(index)
            let system = systemSamples.sample(at: frame, cursor: &systemIndex)
            if !emittedSystemSignal && (system.left != 0 || system.right != 0) {
                emittedSystemSignal = true
            }
            let microphone = isMicrophoneMuted ? .silence : microphoneSamples.sample(at: frame, cursor: &micIndex)
            if splitAudio != nil || (subtitleAudio != nil && frame >= (captionStartFrame ?? startFrame)) {
                micCaption.append((microphone.left + microphone.right) * 0.5)
                systemCaption.append((system.left + system.right) * 0.5)
            }
            left.append(mix(system.left, microphone.left))
            right.append(mix(system.right, microphone.right))
        }

        if let splitAudio {
            splitAudio(.init(startFrame: startFrame, left: systemCaption, right: micCaption))
            if let captionStartFrame, captionStartFrame > startFrame, subtitleAudio != nil {
                let offset = Int(min(Int64(micCaption.count), captionStartFrame - startFrame))
                micCaption.removeFirst(offset)
                systemCaption.removeFirst(offset)
            }
        }
        if !micCaption.isEmpty { subtitleAudio?(CaptionAudioBlock(microphone: micCaption, system: systemCaption)) }
        return MixedAudioBlock(startFrame: startFrame, left: left, right: right)
    }

    private mutating func consumePendingSamples(through frame: Int64) {
        systemSamples.consume(before: frame)
        microphoneSamples.consume(before: frame)
    }

    private func mix(_ systemSample: Float, _ microphoneSample: Float) -> Float {
        let mixed = (systemSample + microphoneSample) * 0.48
        guard abs(mixed) > 1 else {
            return mixed
        }

        let normalized = Float(tanh(Double(mixed) * 1.15) / tanh(1.15))
        return min(max(normalized, -1), 1)
    }
}

private enum EmissionPolicy {
    case live
    case pressure
    case final
}

private struct PendingSegment {
    let startFrame: Int64
    let frameCount: Int

    var endFrame: Int64 {
        startFrame + Int64(frameCount)
    }
}

private struct StereoSample {
    let left: Float
    let right: Float

    static let silence = StereoSample(left: 0, right: 0)
}

// Sorted, disjoint ranges retain the original channel arrays. Appending ordinary
// contiguous capture buffers never inserts or hashes individual samples.
private struct SampleSpan {
    var range: Range<Int64>
    let origin: Int64
    let block: AudioFrameBlock?
}

private struct PendingSamples {
    private var spans: [SampleSpan] = []
    private(set) var count = 0

    mutating func insert(_ span: SampleSpan) {
        if let end = spans.last?.range.upperBound, end > span.range.lowerBound {
            var replacement: [SampleSpan] = []
            for var old in spans {
                let overlap = old.range.clamped(to: span.range)
                if overlap.isEmpty { replacement.append(old); continue }
                count -= overlap.count
                let previous = old.range
                if previous.lowerBound < overlap.lowerBound {
                    old.range = previous.lowerBound..<overlap.lowerBound
                    replacement.append(old)
                }
                if previous.upperBound > overlap.upperBound {
                    old.range = overlap.upperBound..<previous.upperBound
                    replacement.append(old)
                }
            }
            let index = replacement.firstIndex { $0.range.lowerBound > span.range.lowerBound } ?? replacement.endIndex
            replacement.insert(span, at: index)
            spans = replacement
        } else {
            spans.append(span)
        }
        count += span.range.count
    }

    func first(atOrAfter frame: Int64) -> Int64? {
        spans.first { $0.range.upperBound > frame }.map { max(frame, $0.range.lowerBound) }
    }

    func endContaining(_ frame: Int64) -> Int64 {
        spans.first { $0.range.upperBound > frame && $0.range.lowerBound <= frame }?.range.upperBound ?? frame
    }

    func sample(at frame: Int64, cursor: inout Int) -> StereoSample {
        while cursor < spans.count && spans[cursor].range.upperBound <= frame { cursor += 1 }
        guard cursor < spans.count, spans[cursor].range.lowerBound <= frame,
              let block = spans[cursor].block else { return .silence }
        let i = Int(frame - spans[cursor].origin)
        return StereoSample(left: block.left[i], right: block.right[i])
    }

    mutating func consume(before frame: Int64) {
        let first = spans.firstIndex { $0.range.upperBound > frame } ?? spans.endIndex
        for span in spans[..<first] { count -= span.range.count }
        spans.removeFirst(first)
        if let span = spans.first, span.range.lowerBound < frame {
            count -= Int(frame - span.range.lowerBound)
            spans[0].range = frame..<span.range.upperBound
        }
    }
}
