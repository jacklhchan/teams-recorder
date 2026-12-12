import CoreImage
import Foundation

/// Admission uses monotonic time and happens before retaining or scaling a frame.
struct ScreenThumbnailGate {
    private var revision: UInt64?
    private var lastTime: TimeInterval?

    mutating func reset(revision: UInt64?) {
        self.revision = revision
        lastTime = nil
    }

    mutating func admit(revision: UInt64, now: TimeInterval) -> Bool {
        guard self.revision == revision,
              lastTime.map({ now - $0 >= 3 }) ?? true else { return false }
        lastTime = now
        return true
    }
}

/// At most one low-resolution conversion in flight; never queues full-size frames.
final class ScreenThumbnailRenderer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "recorder.screen-thumbnail", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var gate = ScreenThumbnailGate()
    private var revision: CaptureFilterRevision?
    private var generation: UInt64 = 0
    private var busy = false

    func configure(revision: CaptureFilterRevision?) {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        self.revision = revision
        gate.reset(revision: revision?.revision)
    }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == token && revision != nil
    }

    func submit(_ frame: ScreenVideoFrame, completion: @escaping @Sendable (CGImage, UInt64) -> Void) {
        lock.lock()
        guard !busy, frame.filterRevision == revision,
              frame.status == .complete || frame.status == .idle,
              gate.admit(revision: frame.filterRevision.revision, now: ProcessInfo.processInfo.systemUptime) else {
            lock.unlock()
            return
        }
        busy = true
        let token = generation
        lock.unlock()
        queue.async { [self] in
            defer {
                lock.lock()
                busy = false
                lock.unlock()
            }
            guard isCurrent(token) else { return }
            let source = CIImage(cvPixelBuffer: frame.pixelBuffer)
            let scale = min(1, 240 / max(source.extent.width, source.extent.height))
            let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let image = context.createCGImage(small, from: small.extent), isCurrent(token) else { return }
            completion(image, token)
        }
    }
}
