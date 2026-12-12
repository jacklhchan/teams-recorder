@preconcurrency import ScreenCaptureKit
import AppKit
import Foundation

/// Separate ScreenCaptureKit stream, tap queue, PCM conversion and writer.
/// No video output, second microphone, all-system fallback or automatic PID change.
final class TeamsSafetyStream: NSObject, SCStreamOutput, SCStreamDelegate {
    private let process: NSRunningApplication
    private let application: CaptureApplication
    private let converter = PersistentAudioResampler(source: .system)
    private let receive: (AudioFrameBlock) -> Void
    private let lost: @MainActor (TeamsSafetyStream, Bool) -> Void
    private let queue = DispatchQueue(label: "recorder.teams.spare", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    private var stream: SCStream?

    init(application: CaptureApplication, process: NSRunningApplication,
         receive: @escaping (AudioFrameBlock) -> Void,
         lost: @escaping @MainActor (TeamsSafetyStream, Bool) -> Void) {
        self.application = application
        self.process = process
        self.receive = receive
        self.lost = lost
    }

    @MainActor func start() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard !process.isTerminated, process.processIdentifier == application.processID,
                  process.bundleIdentifier == "com.microsoft.teams2",
                  application.bundleIdentifier == process.bundleIdentifier,
                  let display = ScreenCaptureSource.mainDisplay(in: content) else {
                lost(self, false)
                return
            }
            let filter = try ScreenCaptureSource.makeFilter(selection: .application(application),
                                                           content: content, display: display)
            let configuration = SCStreamConfiguration()
            configuration.capturesAudio = true
            configuration.captureMicrophone = false
            configuration.excludesCurrentProcessAudio = true
            configuration.channelCount = 2
            configuration.sampleRate = 48_000
            configuration.width = 4
            configuration.height = 4
            configuration.minimumFrameInterval = .init(value: 1, timescale: 1)
            let tap = SCStream(filter: filter, configuration: configuration, delegate: self)
            guard !lock.withLock({ stopped }) else { return }
            try tap.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await tap.startCapture()
            if lock.withLock({ () -> Bool in
                guard !stopped else { return true }
                stream = tap
                return false
            }) { try? await tap.stopCapture() }
        } catch {
            let event = CaptureErrorMapper.event(for: error as NSError)
            lost(self, event == .screenRecordingPermissionDenied || event == .streamStoppedByUser)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, !process.isTerminated,
              let packet = try? SampleBufferConverter.copy(buffer),
              let block = try? converter.process(packet) else { return }
        lock.withLock {
            guard !stopped, self.stream === stream else { return }
            receive(block)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let reason = CaptureErrorMapper.event(for: error as NSError)
        Task { @MainActor [weak self] in
            guard let self else { return }
            lost(self, reason == .streamStoppedByUser || reason == .screenRecordingPermissionDenied)
        }
    }

    func stop() {
        let tap = lock.withLock { () -> SCStream? in
            stopped = true
            defer { stream = nil }
            return stream
        }
        tap?.stopCapture(completionHandler: { _ in })
    }
}
