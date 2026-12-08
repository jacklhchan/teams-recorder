import Foundation

/// Stereo PCM already mixed through the same mute gate as a recording.
/// A gap starts a new suffix so old audio cannot be joined to a later call.
final class TeamsOpeningAudioBuffer {
    static let maximumFrames = 12 * 48_000
    private let capacity: Int
    private var left: [Float]
    private var right: [Float]
    private var writeIndex = 0
    private var frameCount = 0
    private var endFrame: Int64?

    init(capacity: Int = TeamsOpeningAudioBuffer.maximumFrames) {
        precondition(capacity > 0)
        self.capacity = capacity
        left = .init(repeating: 0, count: capacity)
        right = .init(repeating: 0, count: capacity)
    }

    func append(_ block: MixedAudioBlock) {
        let count = block.left.count
        guard count > 0, count == block.right.count else { return }
        if endFrame != block.startFrame { frameCount = 0 }
        let retained = min(count, capacity)
        var offset = count - retained
        while offset < count {
            let length = min(count - offset, capacity - writeIndex)
            let target = writeIndex..<(writeIndex + length)
            let source = offset..<(offset + length)
            left.replaceSubrange(target, with: block.left[source])
            right.replaceSubrange(target, with: block.right[source])
            offset += length
            writeIndex = (writeIndex + length) % capacity
        }
        frameCount = min(capacity, frameCount + retained)
        endFrame = block.startFrame + Int64(count)
    }

    func snapshot(maximumFrames: Int = TeamsOpeningAudioBuffer.maximumFrames) -> MixedAudioBlock? {
        let count = min(frameCount, maximumFrames)
        guard count > 0, let endFrame else { return nil }
        let start = (writeIndex - count + capacity) % capacity
        let first = min(count, capacity - start)
        let head = start..<(start + first)
        let tail = 0..<(count - first)
        return MixedAudioBlock(startFrame: endFrame - Int64(count),
                               left: Array(left[head] + left[tail]),
                               right: Array(right[head] + right[tail]),
                               isOpeningAudio: true)
    }
}
