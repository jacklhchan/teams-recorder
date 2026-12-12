@preconcurrency import AVFoundation
import CoreVideo
import Darwin
import XCTest
@testable import RecorderApp

final class MuxedMediaWriterIntegrationTests: XCTestCase {
    func testTeamsEnumerationMissDoesNotSilenceRestOfMP4WithMutedMic() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        try await appendVideo(writer, color: 0, at: .zero)
        var state = SelectedApplicationSessionState(application: .init(
            processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams"))
        var mixer = try TimestampedAudioMixer(sampleRate: 48_000, blockFrames: 4_800)
        mixer.isMicrophoneMuted = true
        let tone = (0..<4_800).map { Float(sin(Double($0) * .pi / 50)) * 0.4 }
        let mic = [Float](repeating: 0.1, count: tone.count)
        for i in 0..<10 {
            let snapshot = try XCTUnwrap(state.livenessSnapshot)
            if state.observeLiveness(for: snapshot, listed: i != 3, process: .original) != nil {
                mixer.setSystemSourceConnected(false)
            }
            let start = Int64(i * tone.count)
            let system = try AudioFrameBlock.stereo(source: .system, startFrame: start, left: tone, right: tone)
            let microphone = try AudioFrameBlock.stereo(source: .microphone, startFrame: start, left: mic, right: mic)
            for block in mixer.push(system) + mixer.push(microphone) {
                try writer.appendAudio(.init(block: block, presentationTime: time(block.startFrame)))
            }
        }
        try await appendVideo(writer, color: 0, at: time(43_200))
        try await writer.finish(at: time(48_000))
        let asset = AVURLAsset(url: fixture.url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var audible = Set<Int>()
        while let sample = output.copyNextSampleBuffer() {
            let data = try XCTUnwrap(sample.dataBuffer)
            var pcm = [Float](repeating: 0, count: data.dataLength / 4)
            XCTAssertEqual(CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: data.dataLength,
                                                      destination: &pcm), noErr)
            // AVAssetReader batches multiple AAC frames in a single buffer.
            let first = Int((sample.presentationTimeStamp.seconds * 48_000).rounded())
            for channelIndex in stride(from: 0, to: pcm.count, by: 2) where abs(pcm[channelIndex]) > 0.05 {
                audible.insert((first + channelIndex / 2) / 4_800)
            }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(audible.intersection(0..<10), Set(0..<10))
    }

    // Real AVFoundation regression: measure this test process, not other running apps.
    func testRealWriterAcceptsFullOpeningPrefixAndLiveAudio() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        let count = TeamsOpeningAudioBuffer.maximumFrames
        var prefix = audioBlock(start: 0, frames: count, value: 0.1).block
        prefix.isOpeningAudio = true
        try await appendVideo(writer, color: 0, at: .zero)
        try writer.appendAudio(.init(block: prefix, presentationTime: .zero))
        try writer.appendAudio(audioBlock(start: Int64(count), frames: 4_800, value: 0.2))
        try await appendVideo(writer, color: 0, at: time(Int64(count)))
        try await writer.finish(at: time(Int64(count + 4_800)))
        let inspection = try await inspect(fixture.url)
        XCTAssertLessThan(try XCTUnwrap(inspection.audio.first).seconds, 0.1)
        XCTAssertEqual(inspection.audioEnd.seconds, 12.1, accuracy: 0.03)
    }

    func testRealWriterDoesNotSpinBetweenAudioBatches() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        try await appendVideo(writer, color: 0, at: .zero)
        try writer.appendAudio(audioBlock(start: 0, frames: 4_800, value: 0.1))
        try await Task.sleep(for: .milliseconds(200))
        func cpuSeconds() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let start = cpuSeconds()
        try await Task.sleep(for: .milliseconds(600))
        let cpu = cpuSeconds() - start
        print("Writer inter-batch CPU seconds: \(cpu)")
        // Generous headroom for asynchronous encoder work; a busy loop uses ~0.6 s.
        XCTAssertLessThan(cpu, 0.20, "Writer must sleep while waiting for new audio")
        try writer.appendAudio(audioBlock(start: 4_800, frames: 4_800, value: -0.1))
        try await appendVideo(writer, color: 0, at: time(4_800))
        try await writer.finish(at: time(9_600))
        let inspected = try await inspect(fixture.url)
        XCTAssertFalse(inspected.video.isEmpty)
    }

    func testProductionDimensionsFrameRateAndBitratesAreStable() {
        let profile = MuxedMediaProfile.production(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(profile.width, 1_600)
        XCTAssertEqual(profile.height, 900)
        XCTAssertEqual(profile.maximumFramesPerSecond, 10)
        XCTAssertEqual(profile.videoBitRate, 1_200_000)
        XCTAssertEqual(profile.audioBitRate, 128_000)
        let settings = MuxedMediaWriter.productionSettings(profile: profile)
        XCTAssertEqual(settings.video[AVVideoCodecKey] as? AVVideoCodecType, .hevc)
        XCTAssertEqual(settings.video[AVVideoWidthKey] as? Int, 1_600)
        XCTAssertEqual(settings.video[AVVideoHeightKey] as? Int, 900)
        XCTAssertEqual((settings.video[AVVideoCompressionPropertiesKey] as? [String: Any])?[AVVideoAverageBitRateKey] as? Int, 1_200_000)
        XCTAssertEqual(
            (settings.video[AVVideoCompressionPropertiesKey] as? [String: Any])?[AVVideoExpectedSourceFrameRateKey] as? Int,
            10
        )
        XCTAssertEqual(
            (settings.video[AVVideoCompressionPropertiesKey] as? [String: Any])?[AVVideoAllowFrameReorderingKey] as? Bool,
            false
        )
        XCTAssertEqual(settings.audio[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
        XCTAssertEqual(settings.audio[AVSampleRateKey] as? Int, 48_000)
        XCTAssertEqual(settings.audio[AVNumberOfChannelsKey] as? Int, 2)
        XCTAssertEqual(settings.audio[AVEncoderBitRateKey] as? Int, 128_000)
    }

    func testProductionSettingsPreferButDoNotRequireHardwareHEVC() {
        let settings = MuxedMediaWriter.productionSettings(profile: .production(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        let specification = settings.video[AVVideoEncoderSpecificationKey] as? [String: Any]
        XCTAssertEqual(specification?["EnableHardwareAcceleratedVideoEncoder"] as? Bool, true)
        XCTAssertNil(specification?["RequireHardwareAcceleratedVideoEncoder"])
    }

    func testCriticalVideoBypassesCadenceAndTreatsBackpressureAsTerminal() throws {
        let backend = FakeBackend(readiness: true, videoResults: [true, true])
        let writer = try MuxedMediaWriter(backend: backend)
        let frame = try pixelBuffer(width: 1_600, height: 900, color: 0)

        try writer.appendVideo(frame, at: .zero)
        try writer.appendCriticalVideo(frame, at: time(2_400))

        let rejectedBackend = FakeBackend(readiness: true, videoResults: [false])
        let rejectedWriter = try MuxedMediaWriter(backend: rejectedBackend)
        XCTAssertThrowsError(try rejectedWriter.appendCriticalVideo(frame, at: .zero)) {
            XCTAssertEqual(
                $0 as? MuxedMediaWriterError,
                .criticalVideoAppendFailed
            )
        }
    }

    func testCriticalVideoWaitsForTransientEncoderBackpressureWithoutDropping() throws {
        let backend = FakeBackend(readiness: true, videoResults: [true], videoReadiness: [false, false, true])
        let writer = try MuxedMediaWriter(backend: backend)
        let frame = try pixelBuffer(width: 1_600, height: 900, color: 0)

        try writer.appendCriticalVideo(frame, at: time(2_400))
        XCTAssertEqual(backend.videoAppendCalls, 1)
        XCTAssertEqual(backend.cancelCalls, 0)
    }

    func testFinishExtendsSessionPastFutureCriticalFrameByOneEncodedTick() async throws {
        let backend = FakeBackend(readiness: true, videoResults: [true, true])
        let writer = try MuxedMediaWriter(backend: backend)
        let frame = try pixelBuffer(width: 1_600, height: 900, color: 0)
        try writer.appendVideo(frame, at: time(4_800))
        try writer.appendCriticalVideo(frame, at: time(4_880))

        let finish = Task { try await writer.finish(at: time(4_801)) }
        await fulfillAsync { backend.finishCalls == 1 }

        XCTAssertEqual(backend.endSessionTime, time(4_960))
        backend.completeFinish()
        try await finish.value
    }

    func testReadinessRecoveryDrainsFIFOInPTSOrderAndFinishesOnce() async throws {
        let backend = FakeBackend(readiness: false)
        let scheduler = ManualTimeoutScheduler()
        let writer = try MuxedMediaWriter(backend: backend, timeoutScheduler: scheduler)
        try writer.appendAudio(audioBlock(start: 0, frames: 24_000, value: 0.1))
        try writer.appendAudio(audioBlock(start: 24_000, frames: 24_000, value: -0.1))
        XCTAssertEqual(backend.audioPTS, [])
        let finish = Task { try await writer.finish(at: time(48_000)) }
        backend.setReady(false)
        backend.setReady(false)
        backend.setReady(true)
        await fulfillAsync { backend.finishCalls == 1 }
        backend.completeFinish()
        try await finish.value
        XCTAssertEqual(backend.audioPTS, [time(0), time(24_000)])
        XCTAssertEqual(backend.finishCalls, 1)
        XCTAssertEqual(backend.cancelCalls, 0)
    }

    func testAppendFalseRetainsFIFOAndFailedBackendLatchesFirstTerminalError() async throws {
        let backend = FakeBackend(readiness: true, appendResults: [false, true])
        let writer = try MuxedMediaWriter(backend: backend)
        try writer.appendAudio(audioBlock(start: 0, frames: 24_000, value: 0.1))
        XCTAssertEqual(backend.audioPTS, [])
        backend.fireReadiness()
        await fulfillAsync { backend.audioPTS.count == 1 }
        XCTAssertEqual(backend.audioPTS, [time(0)])

        let failed = FakeBackend(readiness: true, appendResults: [false], failureOnAppendFalse: "disk failed")
        let failedWriter = try MuxedMediaWriter(backend: failed)
        XCTAssertThrowsError(try failedWriter.appendAudio(audioBlock(start: 0, frames: 1, value: 0))) { error in
            XCTAssertEqual(error as? MuxedMediaWriterError, .writerFailed(description: "disk failed"))
        }
        XCTAssertThrowsError(try failedWriter.appendVideo(try! self.pixelBuffer(width: 1_600, height: 900, color: 0), at: .zero)) {
            XCTAssertEqual($0 as? MuxedMediaWriterError, .writerFailed(description: "disk failed"))
        }
        XCTAssertEqual(failed.cancelCalls, 1)
    }

    func testFiveSecondFIFOBoundaryOverflowAndFirstErrorLatching() async throws {
        let backend = FakeBackend(readiness: false)
        let writer = try MuxedMediaWriter(backend: backend)
        try writer.appendAudio(audioBlock(start: 0, frames: 240_000, value: 0))
        XCTAssertThrowsError(try writer.appendAudio(audioBlock(start: 240_000, frames: 1, value: 0))) { error in
            guard case .audioFIFOOverflow = error as? MuxedMediaWriterError else { return XCTFail("expected FIFO overflow") }
        }
        XCTAssertThrowsError(try writer.appendAudio(audioBlock(start: 240_001, frames: 1, value: 0))) { error in
            guard case .audioFIFOOverflow = error as? MuxedMediaWriterError else { return XCTFail("first error was lost") }
        }
        XCTAssertEqual(backend.cancelCalls, 1)
        await XCTAssertThrowsErrorAsync(try await writer.finish(at: time(240_001))) {
            guard case .audioFIFOOverflow = $0 as? MuxedMediaWriterError else {
                return XCTFail("terminal FIFO error should survive finish")
            }
        }
        XCTAssertEqual(backend.cancelCalls, 1)
    }

    func testNotReadyBackendFailureWinsOverTimeoutAndCancelsOnce() async throws {
        let backend = FakeBackend(readiness: false)
        let scheduler = ManualTimeoutScheduler()
        let writer = try MuxedMediaWriter(backend: backend, timeoutScheduler: scheduler)
        try writer.appendAudio(audioBlock(start: 0, frames: 1, value: 0))

        let completion = Task { try await writer.finish(at: time(1)) }
        await fulfillAsync { scheduler.count == 1 }
        backend.setFailure("writer failed while not ready")
        backend.fireReadiness()
        await XCTAssertThrowsErrorAsync(try await completion.value) {
            XCTAssertEqual($0 as? MuxedMediaWriterError, .writerFailed(description: "writer failed while not ready"))
        }

        scheduler.fire()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(backend.cancelCalls, 1)
    }

    func testNegativeFinishEndTimeIsRejected() async throws {
        let backend = FakeBackend(readiness: true)
        let writer = try MuxedMediaWriter(backend: backend)
        await XCTAssertThrowsErrorAsync(try await writer.finish(at: time(-1))) {
            XCTAssertEqual($0 as? MuxedMediaWriterError, .invalidPresentationTime)
        }
        XCTAssertEqual(backend.cancelCalls, 0)
    }

    func testTimeoutBeforeDrainAndAfterFinishAreExactlyOnce() async throws {
        let drainBackend = FakeBackend(readiness: false)
        let drainScheduler = ManualTimeoutScheduler()
        let drainWriter = try MuxedMediaWriter(backend: drainBackend, timeoutScheduler: drainScheduler)
        try drainWriter.appendAudio(audioBlock(start: 0, frames: 1, value: 0))
        let drainFinish = Task { try await drainWriter.finish(at: time(1)) }
        await fulfillAsync { drainScheduler.count == 1 }
        drainScheduler.fire()
        await XCTAssertThrowsErrorAsync(try await drainFinish.value) { XCTAssertEqual($0 as? MuxedMediaWriterError, .finishTimedOut) }
        XCTAssertEqual(drainBackend.cancelCalls, 1)

        let finishBackend = FakeBackend(readiness: true)
        let finishScheduler = ManualTimeoutScheduler()
        let finishWriter = try MuxedMediaWriter(backend: finishBackend, timeoutScheduler: finishScheduler)
        let lateFinish = Task { try await finishWriter.finish(at: .zero) }
        await fulfillAsync { finishBackend.finishCalls == 1 && finishScheduler.count == 1 }
        finishScheduler.fire()
        await XCTAssertThrowsErrorAsync(try await lateFinish.value) { XCTAssertEqual($0 as? MuxedMediaWriterError, .finishTimedOut) }
        finishBackend.completeFinish()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(finishBackend.cancelCalls, 1)
    }

    func testClosedAndDroppableVideoAreNonTerminal() async throws {
        let backend = FakeBackend(readiness: true, videoResults: [false, true])
        let writer = try MuxedMediaWriter(backend: backend)
        XCTAssertThrowsError(try writer.appendVideo(try pixelBuffer(width: 1_600, height: 900, color: 0), at: .zero)) { XCTAssertEqual($0 as? MuxedMediaWriterError, .videoAppendDropped) }
        try writer.appendVideo(try pixelBuffer(width: 1_600, height: 900, color: 0), at: time(4_800))
        let first = Task { try await writer.finish(at: time(4_800)) }
        await fulfillAsync { backend.finishCalls == 1 }
        let second = Task { try await writer.finish(at: time(4_800)) }
        await XCTAssertThrowsErrorAsync(try await second.value) { XCTAssertEqual($0 as? MuxedMediaWriterError, .closed) }
        XCTAssertThrowsError(try writer.appendAudio(audioBlock(start: 4_800, frames: 1, value: 0))) { XCTAssertEqual($0 as? MuxedMediaWriterError, .closed) }
        backend.completeFinish()
        try await first.value
    }

    func testAudioBeforeRealScreenFrameAndSeekableMP4() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        try writer.appendAudio(audioBlock(start: 0, frames: 9_600, value: 0.1))
        try await appendVideo(writer, color: 0, at: .zero)
        try await appendVideo(writer, color: 80, at: time(9_600))
        try writer.appendAudio(audioBlock(start: 9_600, frames: 9_600, value: -0.1))
        try await appendVideo(writer, color: 0, at: time(14_400))
        try await writer.finish(at: time(19_200))
        let requestedSeekStart = time(9_600)
        XCTAssertGreaterThan(CMTimeCompare(requestedSeekStart, .zero), 0)
        let inspected = try await inspect(fixture.url, seekAt: requestedSeekStart)
        XCTAssertEqual(inspected.video.count, 3)
        XCTAssertEqual(inspected.video.map(\.colorClass), [.black, .real, .black])
        XCTAssertGreaterThanOrEqual(
            CMTimeCompare(try XCTUnwrap(inspected.seekVideo.first).pts, requestedSeekStart),
            0,
            "AVAssetReader timeRange should trim to the requested nonzero start"
        )
        let firstRealVideoPTS = try XCTUnwrap(inspected.video.first { $0.colorClass == .real }).pts
        XCTAssertLessThan(try XCTUnwrap(inspected.audio.first), firstRealVideoPTS)
    }

    func testNeverEnabledScreenRemainsValidMP4() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        try await appendVideo(writer, color: 0, at: .zero)
        try writer.appendAudio(audioBlock(start: 0, frames: 14_400, value: 0.1))
        try await appendVideo(writer, color: 0, at: time(9_600))
        try await writer.finish(at: time(14_400))
        let inspected = try await inspect(fixture.url)
        XCTAssertTrue(inspected.video.allSatisfy { $0.colorClass == .black })
    }

    func testDisableDuringVideoLeadTurnsEncodedMP4BlackAtNextTick() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        let revision = CaptureFilterRevision(sessionGeneration: 1, revision: 1)
        var gate = VideoGate(activeFilterRevision: revision)
        _ = gate.start(at: .zero)
        try await appendVideo(writer, color: 0, at: .zero)
        try writer.appendAudio(audioBlock(start: 0, frames: 3_840, value: 0.1))
        _ = gate.setScreenIntent(true, at: .zero)
        let videoTime = time(4_800)
        XCTAssertEqual(gate.submitFrame(at: videoTime, isComplete: true, sourceAvailable: true, filterRevision: revision), [.appendReal(videoTime)])
        try await appendVideo(writer, color: 100, at: videoTime)
        gate.commitRealFrame(at: videoTime)

        for case let .appendClosingBlack(pts) in gate.setScreenIntent(false, at: time(3_840)) {
            try writer.appendCriticalVideo(try pixelBuffer(width: 1_600, height: 900, color: 0), at: pts)
            gate.commitClosingBlack(at: pts)
        }
        try writer.appendAudio(audioBlock(start: 3_840, frames: 15_360, value: 0.1))
        try await writer.finish(at: time(19_200))
        // Closing black is critical and intentionally bypasses normal 10 fps cadence.
        let video = try await readVideo(url: fixture.url, timeRange: nil)
        XCTAssertEqual(video.map(\.colorClass), [.black, .real, .black])
        XCTAssertEqual(CMTimeCompare(try XCTUnwrap(video.last).pts, time(4_880)), 0)
        let audio = try await readAudio(url: fixture.url)
        XCTAssertGreaterThan(try XCTUnwrap(audio.last), time(4_880))
    }

    func testDisabledAtStopContainsRealThenFinalBlack() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }

        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        try await appendVideo(writer, color: 0, at: .zero)
        try writer.appendAudio(audioBlock(start: 0, frames: 19_200, value: 0.1))
        try await appendVideo(writer, color: 100, at: time(4_800))
        try await appendVideo(writer, color: 0, at: time(14_400))
        try await writer.finish(at: time(19_200))

        let inspected = try await inspect(fixture.url)
        XCTAssertEqual(inspected.video.map(\.colorClass), [.black, .real, .black])
        XCTAssertLessThanOrEqual(inspected.avEndDifference, 0.1 + 0.03)
    }

    func testTwoIntervalsNormalizedCanvasAndDroppedFrameThenOutput() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        try await appendVideo(writer, color: 0, at: .zero)
        try writer.appendAudio(audioBlock(start: 0, frames: 28_800, value: 0.1))
        let wideSource = SyntheticSource(width: 1_920, height: 1_080, color: 50)
        let tallSource = SyntheticSource(width: 900, height: 1_600, color: 150)
        XCTAssertNotEqual(wideSource.size, tallSource.size)
        // The source normalizer is upstream of this writer. It emits its fixed canvas here.
        try writer.appendVideo(try normalize(source: wideSource), at: time(4_800))
        XCTAssertThrowsError(try writer.appendVideo(try pixelBuffer(width: 1_600, height: 900, color: 100), at: time(7_200))) { XCTAssertEqual($0 as? MuxedMediaWriterError, .videoAppendDropped) }
        try await appendVideo(writer, color: 0, at: time(9_600))
        try writer.appendVideo(try normalize(source: tallSource), at: time(14_400))
        try await appendVideo(writer, color: 0, at: time(19_200))
        try await writer.finish(at: time(28_800))
        let inspected = try await inspect(fixture.url)
        XCTAssertEqual(inspected.video.map(\.colorClass), [.black, .real, .black, .real, .black])
        XCTAssertEqual(inspected.dimensions, CGSize(width: 1_600, height: 900))
    }

    func testSparseStaticIntervalProducesPresentationSafeCompressedTimings() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }

        let writer = try MuxedMediaWriter(url: fixture.url, profile: fixture.profile)
        let screenStart: Int64 = 559_839
        let audioEnd: Int64 = 1_964_001

        try await appendVideo(writer, color: 0, at: .zero)
        for start in stride(from: Int64(0), to: audioEnd, by: 48_000) {
            try writer.appendAudio(audioBlock(
                start: start,
                frames: Int(min(48_000, audioEnd - start)),
                value: 0.1
            ))
        }
        try await appendVideo(writer, color: 80, at: time(screenStart))
        try await appendVideo(writer, color: 80, at: time(screenStart + 4_800))
        try await appendVideo(writer, color: 80, at: time(screenStart + 9_600))
        try writer.appendCriticalVideo(
            try pixelBuffer(width: 1_600, height: 900, color: 0),
            at: time(audioEnd - 80)
        )
        try await writer.finish(at: time(audioEnd))

        let timings = try await readCompressedVideoTimings(url: fixture.url)
        XCTAssertGreaterThanOrEqual(timings.count, 5)
        XCTAssertTrue(timings.allSatisfy { $0.pts.isValid && $0.pts.isNumeric })
        XCTAssertStrictlyIncreasing(timings.map(\.pts))
        let invalidDTSIndices = timings.indices.filter {
            !timings[$0].rawDTS.isValid || !timings[$0].rawDTS.isNumeric
        }
        XCTAssertTrue(
            invalidDTSIndices.isEmpty
                || invalidDTSIndices == [timings.startIndex]
                || invalidDTSIndices.count == timings.count
        )
        let effectiveDTS = timings.map {
            $0.rawDTS.isValid && $0.rawDTS.isNumeric ? $0.rawDTS : $0.pts
        }
        XCTAssertStrictlyIncreasing(effectiveDTS)
        for timing in timings {
            let decodeTime = timing.rawDTS.isValid && timing.rawDTS.isNumeric
                ? timing.rawDTS
                : timing.pts
            XCTAssertGreaterThanOrEqual(
                CMTimeCompare(timing.pts, decodeTime),
                0,
                "compressed HEVC samples must not present before decode time"
            )
        }
        let asset = AVURLAsset(url: fixture.url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let videoTrack = try XCTUnwrap(videoTracks.first)
        let videoTimescale = try await videoTrack.load(.naturalTimeScale)
        XCTAssertEqual(
            videoTimescale,
            MuxedMediaProfile.encodedVideoTimescale
        )
    }

    private func makeFixture() throws -> (url: URL, folder: URL, profile: MuxedMediaProfile) {
        let root = URL(fileURLWithPath: "/private/tmp/recorder-task5-media", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder.appendingPathComponent("fixture.mp4"), folder, .production(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
    }

    private func audioBlock(start: Int64, frames: Int, value: Float) -> TimedMixedAudioBlock {
        .init(block: .init(startFrame: start, left: Array(repeating: value, count: frames), right: Array(repeating: value, count: frames)), presentationTime: time(start))
    }
    private func time(_ frames: Int64) -> CMTime { .init(value: frames, timescale: 48_000) }

    private func pixelBuffer(width: Int, height: Int, color: UInt8) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &result), kCVReturnSuccess)
        let buffer = try XCTUnwrap(result)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            memset(try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane)), plane == 0 ? Int32(color) : 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        return buffer
    }

    private func appendVideo(_ writer: MuxedMediaWriter, color: UInt8, at pts: CMTime) async throws {
        let buffer = try pixelBuffer(width: 1_600, height: 900, color: color)
        for _ in 0..<100 {
            do {
                try writer.appendVideo(buffer, at: pts)
                return
            } catch MuxedMediaWriterError.videoAppendDropped {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        throw MuxedMediaWriterError.videoAppendDropped
    }

    private enum ColorClass { case black, real }

    private struct SyntheticSource {
        let width: Int
        let height: Int
        let color: UInt8

        var size: CGSize { CGSize(width: width, height: height) }
    }

    private struct Inspection {
        let video: [(pts: CMTime, colorClass: ColorClass)]
        let seekVideo: [(pts: CMTime, colorClass: ColorClass)]
        let audio: [CMTime]
        let audioEnd: CMTime
        let dimensions: CGSize
        let avEndDifference: Double
    }

    private func inspect(_ url: URL, seekAt: CMTime? = nil) async throws -> Inspection {
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videos.count, 1)
        XCTAssertEqual(audios.count, 1)
        let video = try XCTUnwrap(videos.first)
        let audio = try XCTUnwrap(audios.first)
        let videoFormats = try await video.load(.formatDescriptions)
        let vd = try XCTUnwrap(videoFormats.first)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(vd), kCMVideoCodecType_HEVC)
        let audioFormats = try await audio.load(.formatDescriptions)
        let ad = try XCTUnwrap(audioFormats.first)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(ad), kAudioFormatMPEG4AAC)
        let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(ad)?.pointee)
        XCTAssertEqual(stream.mSampleRate, 48_000, accuracy: 0.01)
        XCTAssertEqual(stream.mChannelsPerFrame, 2)
        let videoSamples = try await readVideo(url: url, timeRange: seekAt.map { CMTimeRange(start: $0, duration: .positiveInfinity) })
        let allVideo = try await readVideo(url: url, timeRange: nil)
        let allAudio = try await readAudio(url: url)
        XCTAssertFalse(videoSamples.isEmpty)
        XCTAssertMonotonic(allVideo.map(\.pts))
        XCTAssertFalse(allAudio.isEmpty)
        XCTAssertMonotonic(allAudio)
        for pair in zip(allVideo, allVideo.dropFirst()) { XCTAssertGreaterThanOrEqual(CMTimeGetSeconds(pair.1.pts - pair.0.pts), 0.1 - 0.000_1) }
        let audioEnd = (try await audio.load(.timeRange)).end
        let videoEnd = (try await video.load(.timeRange)).end
        let avEndDifference = abs(CMTimeGetSeconds(videoEnd - audioEnd))
        // AAC encoder priming is permitted up to 30 ms beyond the 100 ms product bound.
        XCTAssertLessThanOrEqual(avEndDifference, 0.13)
        return .init(
            video: allVideo,
            seekVideo: videoSamples,
            audio: allAudio,
            audioEnd: audioEnd,
            dimensions: CGSize(width: Int(CMVideoFormatDescriptionGetDimensions(vd).width), height: Int(CMVideoFormatDescriptionGetDimensions(vd).height)),
            avEndDifference: avEndDifference
        )
    }

    private func normalize(source: SyntheticSource) throws -> CVPixelBuffer {
        let canvas = try pixelBuffer(width: 1_600, height: 900, color: 0)
        CVPixelBufferLockBaseAddress(canvas, [])
        defer { CVPixelBufferUnlockBaseAddress(canvas, []) }

        let scale = min(1_600 / CGFloat(source.width), 900 / CGFloat(source.height))
        let fittedWidth = max(1, Int(CGFloat(source.width) * scale))
        let fittedHeight = max(1, Int(CGFloat(source.height) * scale))
        let xOffset = (1_600 - fittedWidth) / 2
        let yOffset = (900 - fittedHeight) / 2

        guard let luma = CVPixelBufferGetBaseAddressOfPlane(canvas, 0) else {
            throw MuxedMediaWriterError.writerSetupFailed
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(canvas, 0)
        for row in yOffset..<(yOffset + fittedHeight) {
            memset(luma.advanced(by: row * bytesPerRow + xOffset), Int32(source.color), fittedWidth)
        }
        return canvas
    }

    private func readVideo(url: URL, timeRange: CMTimeRange?) async throws -> [(pts: CMTime, colorClass: ColorClass)] {
        let freshAsset = AVURLAsset(url: url)
        let tracks = try await freshAsset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: freshAsset)
        if let timeRange { reader.timeRange = timeRange }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var result: [(CMTime, ColorClass)] = []
        while let sample = output.copyNextSampleBuffer() {
            let pixel = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(pixel, .readOnly)
            let centerX = CVPixelBufferGetWidth(pixel) / 2
            let centerY = CVPixelBufferGetHeight(pixel) / 2
            let value = CVPixelBufferGetBaseAddress(pixel).map {
                $0.advanced(by: centerY * CVPixelBufferGetBytesPerRow(pixel) + centerX * 4).load(as: UInt8.self)
            } ?? 0
            CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
            result.append((CMSampleBufferGetPresentationTimeStamp(sample), value < 10 ? .black : .real))
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "reader incomplete")
        return result
    }

    private func readAudio(url: URL) async throws -> [CMTime] {
        let freshAsset = AVURLAsset(url: url)
        let tracks = try await freshAsset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: freshAsset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())

        var presentationTimes: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            presentationTimes.append(CMSampleBufferGetPresentationTimeStamp(sample))
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "reader incomplete")
        return presentationTimes
    }

    private func readCompressedVideoTimings(url: URL) async throws -> [(pts: CMTime, rawDTS: CMTime)] {
        let freshAsset = AVURLAsset(url: url)
        let tracks = try await freshAsset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: freshAsset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())

        var timings: [(CMTime, CMTime)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sample)
            let decodeTime = CMSampleBufferGetDecodeTimeStamp(sample)
            timings.append((
                presentationTime,
                decodeTime
            ))
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "reader incomplete")
        return timings
    }

    private func XCTAssertMonotonic(
        _ values: [CMTime],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for pair in zip(values, values.dropFirst()) {
            XCTAssertGreaterThanOrEqual(CMTimeCompare(pair.1, pair.0), 0, file: file, line: line)
        }
    }

    private func XCTAssertStrictlyIncreasing(
        _ values: [CMTime],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(values.isEmpty, file: file, line: line)
        for pair in zip(values, values.dropFirst()) {
            XCTAssertGreaterThan(CMTimeCompare(pair.1, pair.0), 0, file: file, line: line)
        }
    }

    private func fulfillAsync(_ predicate: @escaping () -> Bool) async {
        for _ in 0..<100 where !predicate() {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(predicate())
    }

    private func XCTAssertThrowsErrorAsync(
        _ expression: @autoclosure () async throws -> Void,
        _ handler: (Error) -> Void
    ) async {
        do {
            try await expression()
            XCTFail("expected error")
        } catch {
            handler(error)
        }
    }
}

private final class FakeBackend: MuxedMediaWriterBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?
    private var ready: Bool
    private var appendResults: [Bool]
    private var videoResults: [Bool]
    private var videoReadiness: [Bool]
    private(set) var videoAppendCalls = 0
    private let failureOnAppendFalse: String?
    var failureDescription: String?
    var outputURL: URL? { nil }
    private(set) var audioPTS: [CMTime] = []
    private(set) var finishCalls = 0
    private(set) var cancelCalls = 0
    private(set) var endSessionTime: CMTime?
    private var completion: (() -> Void)?

    init(
        readiness: Bool,
        appendResults: [Bool] = [],
        videoResults: [Bool] = [],
        videoReadiness: [Bool] = [],
        failureDescription: String? = nil,
        failureOnAppendFalse: String? = nil
    ) {
        ready = readiness
        self.appendResults = appendResults
        self.videoResults = videoResults
        self.videoReadiness = videoReadiness
        self.failureDescription = failureDescription
        self.failureOnAppendFalse = failureOnAppendFalse
    }

    var isAudioReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }

    var isVideoReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return videoReadiness.isEmpty ? true : videoReadiness.removeFirst()
    }

    func installReadinessHandler(on queue: DispatchQueue, _ handler: @escaping () -> Void) {
        lock.lock()
        self.handler = { queue.async(execute: handler) }
        lock.unlock()
    }

    func appendAudio(_ sample: CMSampleBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let result = appendResults.isEmpty ? true : appendResults.removeFirst()
        if result {
            audioPTS.append(CMSampleBufferGetPresentationTimeStamp(sample))
        } else if let failureOnAppendFalse {
            failureDescription = failureOnAppendFalse
        }
        return result
    }

    func appendVideo(_ pixelBuffer: CVPixelBuffer, at time: CMTime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        videoAppendCalls += 1
        return videoResults.isEmpty ? true : videoResults.removeFirst()
    }
    func endSession(at time: CMTime) {
        lock.lock()
        endSessionTime = time
        lock.unlock()
    }
    func markInputsFinished() {}
    func finish(_ completion: @escaping () -> Void) {
        lock.lock()
        finishCalls += 1
        self.completion = completion
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelCalls += 1
        lock.unlock()
    }

    func setReady(_ value: Bool) {
        lock.lock()
        ready = value
        let handler = self.handler
        lock.unlock()
        handler?()
    }

    func setFailure(_ description: String) {
        lock.lock()
        failureDescription = description
        lock.unlock()
    }

    func fireReadiness() {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?()
    }

    func completeFinish() {
        lock.lock()
        let completion = self.completion
        lock.unlock()
        completion?()
    }
}

private final class ManualTimeoutScheduler: MuxedMediaWriterTimeoutScheduling {
    private struct Entry {
        let queue: DispatchQueue
        let action: () -> Void
    }

    private let lock = NSLock()
    private var entries: [Entry?] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.compactMap { $0 }.count
    }
    func schedule(on queue: DispatchQueue, after: TimeInterval, _ action: @escaping () -> Void) -> MuxedMediaWriterTimeoutToken {
        lock.lock()
        entries.append(Entry(queue: queue, action: action))
        let index = entries.count - 1
        lock.unlock()
        return ManualToken { [weak self] in self?.remove(index) }
    }

    func fire() {
        lock.lock()
        let entry = entries.first ?? nil
        lock.unlock()
        guard let entry else { return }
        entry.queue.async(execute: entry.action)
    }

    private func remove(_ index: Int) {
        lock.lock()
        if entries.indices.contains(index) { entries[index] = nil }
        lock.unlock()
    }
}
private final class ManualToken: MuxedMediaWriterTimeoutToken {
    private let action: () -> Void

    init(_ action: @escaping () -> Void) {
        self.action = action
    }

    func cancel() {
        action()
    }
}
