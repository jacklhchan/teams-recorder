import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import XCTest
@testable import RecorderApp

@MainActor
final class RecordingEngineStateTests: XCTestCase {
    func testProtectedTeamsRecordingPersistsTimedChannelsAndHonorsMuteWithoutCaptions() async throws {
        let (engine, _, source) = coordinatorEngine()
        engine.protectTeamsAudio = true
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try await engine.start(selection: .application(app), microphoneUID: "A", baseFolder: root)
        for i in 0..<2 {
            engine.applyInputMuteToAudioPaths(i == 1)
            let signal = (0..<4800).map { Float(sin(Double($0) * .pi / 48)) * 0.45 }
            source.emit(try block(.system, frame: Int64(i * 4800), samples: signal))
            source.emit(try block(.microphone, frame: Int64(i * 4800), samples: signal))
        }
        _ = await engine.stop()
        let file = try AVAudioFile(forReading: folder.appendingPathComponent("speech-tracks.caf"))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 9600))
        try file.read(into: pcm)
        XCTAssertEqual(pcm.frameLength, 9600)
        guard pcm.frameLength == 9600 else { return }
        let channels = try XCTUnwrap(pcm.floatChannelData)
        func peak(_ channel: Int, _ start: Int) -> Float {
            (start..<(start+3000)).map { abs(channels[channel][$0]) }.max() ?? 0
        }
        XCTAssertGreaterThan(peak(1, 500), 0.2)
        XCTAssertGreaterThan(peak(0, 5500), 0.2)
        XCTAssertLessThan(peak(1, 5500), 0.01)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio-health.json").path))
        let remix = folder.appendingPathComponent("remix.m4a")
        try TrackRemix.export(folder: folder, to: remix, teams: 0, microphone: 1)
        XCTAssertThrowsError(try TrackRemix.export(folder: folder, to: remix, teams: 1, microphone: 1))
        let output = try AVAudioFile(forReading: remix)
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 9600))
        try output.read(into: audio)
        XCTAssertGreaterThan(audio.frameLength, 8500)
        guard audio.frameLength > 8500 else { return }
        let mono = try XCTUnwrap(audio.floatChannelData)[0]
        XCTAssertGreaterThan((500..<3500).map { abs(mono[$0]) }.max() ?? 0, 0.2)
        XCTAssertLessThan((5500..<8500).map { abs(mono[$0]) }.max() ?? 1, 0.01)
    }

    private func webinarModel(_ source: FakeCaptureSource) throws -> (AppModel, WebinarWindow) {
        let root = temporaryFolder()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("yue", forKey: "liveTranscriptLanguage")
        // Destination publication uses O_NOFOLLOW for every ancestor.
        let out = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = AppModel(defaults: defaults,
            appPaths: .init(homeDirectory: root, applicationSupportRoot: root),
            recorder: RecordingEngine(captureSource: source, onRecordingStopped: { result in
                print("Webinar media outcome", result?.health.summary ?? "none", result?.warning ?? "no warning",
                      result?.mediaKind.rawValue ?? "none", result?.recordingURL.lastPathComponent ?? "none")
            }),
            recordingDestinationStore: WebinarTestDestination(url: out),
            inputDevices: { [] }, defaultInputDeviceID: { nil },
            performStartupWork: false, initialOutputFolder: out)
        app.systemAudioPermission = .granted
        app.microphonePermission = .denied
        addTeardownBlock { @MainActor in
            app.shutdown()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: root)
        }
        return (app, WebinarWindow(identity: .init(processID: 80, windowID: 24), title: "Fixture",
                                   name: "Safari", bundleIdentifier: "com.apple.Safari", launchDate: Date()))
    }

    func testWebinarPreviewStopDuringDelayedStartCannotLeaveCaptureRunning() async throws {
        let source = FakeCaptureSource()
        let (model, window) = try webinarModel(source)
        source.pauseStarts = true
        XCTAssertTrue(model.scheduleWebinar(window, preview: true))
        for _ in 0..<100 where !source.hasPausedStart { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(source.hasPausedStart, model.statusMessage)
        XCTAssertEqual(model.stopRecordingFromControl(), .accepted)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(model.isCaptureLifecycleWorking)
        source.resumeAllStarts()
        for _ in 0..<200 where model.isCaptureLifecycleWorking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.recorder.isRecording)
        XCTAssertNil(model.webinarWindow)
        XCTAssertNil(model.webinarSchedule)
        XCTAssertTrue(model.postMeetingJobs.isEmpty)
        if model.recorder.isRecording { _ = await model.recorder.stop() }
    }

    func testScheduledWebinarCancellationAndSingleStartWithRealMovie() async throws {
        let source = FakeCaptureSource()
        let (model, window) = try webinarModel(source)
        let original = model.captureSelection
        XCTAssertFalse(model.scheduleWebinar(window, start: .distantPast))
        XCTAssertTrue(model.scheduleWebinar(window, start: Date().addingTimeInterval(0.1)))
        XCTAssertFalse(model.scheduleWebinar(window, start: Date().addingTimeInterval(0.2)))
        model.cancelWebinarSchedule()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(source.startCount, 0)
        XCTAssertTrue(model.scheduleWebinar(window, start: Date().addingTimeInterval(0.1)))
        for _ in 0..<200 where model.recordingOwnership != .webinar { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.recordingOwnership, .webinar, model.statusMessage)
        XCTAssertEqual(model.captions.activeLanguage, .mandarin)
        XCTAssertEqual(model.captions.selectedLanguage, .cantonese)
        XCTAssertNil(model.webinarSchedule)
        XCTAssertEqual(source.startedSelections, [.application(window.application)])
        XCTAssertFalse(model.scheduleWebinar(window))
        let tone = (0..<960).map { Float(sin(Double($0) * Double.pi / 48)) * 0.5 }
        for frame in 0..<60 {
            source.emit(try block(.system, frame: Int64(frame * 960), samples: tone))
            if frame % 5 == 0 {
                // Use the same IOSurface-backed buffer the real capture writer receives.
                let pixels = try VideoFrameSurface.makeBlack(format: .bgra).pixelBuffer
                CVPixelBufferLockBaseAddress(pixels, [])
                memset(CVPixelBufferGetBaseAddress(pixels), frame < 30 ? 130 : 220, CVPixelBufferGetDataSize(pixels))
                CVPixelBufferUnlockBaseAddress(pixels, [])
                source.emit(video: .init(pixelBuffer: pixels, sourcePTS: CMTime(value: Int64(frame), timescale: 50),
                    status: .complete, filterRevision: CaptureFilterCoordinator.startupRevision))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.stopRecordingFromControl(), .accepted)
        for _ in 0..<400 where model.isCaptureLifecycleWorking || model.statusMessage != "Published" {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertNil(model.webinarWindow)
        XCTAssertEqual(model.captureSelection, original)
        XCTAssertEqual(model.captions.liveLanguageCode, "yue")
        // Startup library refresh is disabled in this isolated fixture. Read the published artifact.
        let session = try XCTUnwrap(RecordingSessionStore.load(from: model.outputFolder).first, model.statusMessage)
        XCTAssertEqual(session.metadata.source, .webinar)
        XCTAssertTrue(model.postMeetingJobs.isEmpty)
        XCTAssertTrue(model.lastHealthReport?.systemSignalSeen == true)
        XCTAssertFalse(model.lastHealthReport?.micSignalSeen == true)
        let asset = AVURLAsset(url: session.recordingURL)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        print("Webinar session", session.recordingURL.lastPathComponent, session.metadata.screenIntervals)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
        guard !video.isEmpty else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        // Exclude the initial black keyframe. Require a frame near the requested midpoint.
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 8)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 8)
        let image = try await generator.image(at: CMTime(value: 1, timescale: 2)).image
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(try XCTUnwrap(context.data).load(as: UInt8.self), 50, "Expected synthetic window content rather than a black fallback")
    }

    func testWebinarReplacesTeamsMonitorPinsVideoAndIgnoresMicrophone() async throws {
        let (engine, media, source) = coordinatorEngine()
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let teams = CaptureApplication(processID: teamsProcessID, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        try await engine.startMonitoring(selection: .application(teams), microphoneUID: "A")
        let window = WebinarWindow(identity: .init(processID: 812, windowID: 42), title: "Session",
                                   name: "Safari", bundleIdentifier: "com.apple.Safari", launchDate: Date())
        _ = try await engine.start(selection: .application(window.application), microphoneUID: "A", baseFolder: root)
        XCTAssertEqual(source.startedSelections, [.application(teams), .application(window.application)])
        XCTAssertNil(source.startedMicrophoneUID)
        XCTAssertFalse(engine.isMicrophoneCaptureConnected)
        XCTAssertFalse(engine.supportsLiveMicrophoneSwitch)
        XCTAssertEqual(media.screenRequests.count, 1)
        XCTAssertEqual(media.screenRequests.first?.window?.windowID, window.identity.windowID)
        XCTAssertEqual(media.screenRequests.first?.revision, CaptureFilterCoordinator.startupRevision)
        await engine.setScreenCaptureRequested(false)
        engine.resetTeamsWindowResolution()
        assertAwaitingFrames(engine.meetingScreenCaptureState, identity: window.identity)
        XCTAssertTrue(source.videoTargets.isEmpty)
        var captions = [CaptionAudioBlock]()
        engine.subtitleAudio = { captions.append($0) }
        source.emit(try block(.system, frame: 100, samples: [0.25, 0.25, 0.25, 0.25]))
        XCTAssertEqual(media.audioBlocks.count, 1, "No microphone packet is required for live output")
        source.emit(try block(.microphone, frame: 104, samples: [0.5, 0.5, 0.5, 0.5]))
        source.emit(try block(.system, frame: 104, samples: [0.25, 0.25, 0.25, 0.25]))
        let original = try videoFrame(seconds: 0)
        source.emit(video: ScreenVideoFrame(pixelBuffer: original.pixelBuffer, sourcePTS: original.sourcePTS,
                                            status: .complete, filterRevision: CaptureFilterCoordinator.startupRevision))
        for _ in 0..<100 {
            if engine.screenThumbnail != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(engine.screenThumbnail)
        XCTAssertEqual(media.videoFrames.count, 1)
        var stop: CaptureEvent?
        engine.onUnexpectedStopRequested = { stop = $0 }
        source.emit(event: .screenTargetLost(CaptureFilterCoordinator.startupRevision))
        await waitUntil { stop != nil }
        assertTargetLost(engine.meetingScreenCaptureState, identity: window.identity)
        XCTAssertEqual(engine.captureStatus, .warning("Webinar window was closed"))
        XCTAssertNil(engine.screenThumbnail)
        _ = await engine.stop()
        XCTAssertEqual(media.audioBlocks.count, 2)
        XCTAssertEqual(media.audioBlocks.last?.left, [0.12, 0.12, 0.12, 0.12])
        XCTAssertEqual(captions.last?.microphone, [0, 0, 0, 0])
        XCTAssertEqual(captions.first?.system, [0.25, 0.25, 0.25, 0.25])
    }

    func testOpeningAudioRequiresUncancelledAutomaticAdmission() async throws {
        for (admitted, cancelled) in [(true, false), (false, false), (true, true)] {
            let (engine, media, source) = coordinatorEngine()
            let root = temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: "A")
            engine.armTeamsOpeningAudio(selection: .allSystemAudio, microphoneUID: "A")
            source.emit(try block(.system, frame: 100, samples: [0.4, 0.4, 0.4, 0.4]))
            source.emit(try block(.microphone, frame: 100, samples: [0.1, 0.1, 0.1, 0.1]))
            if cancelled { engine.discardTeamsOpeningAudio() }
            XCTAssertTrue(media.audioBlocks.isEmpty)
            _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root,
                                       includeOpeningAudio: { admitted })
            source.emit(try block(.system, frame: 104, samples: [0.2, 0.2, 0.2, 0.2]))
            source.emit(try block(.microphone, frame: 104, samples: [0.0, 0.0, 0.0, 0.0]))
            _ = await engine.stop()
            XCTAssertEqual(engine.openingAudioDuration, admitted && !cancelled ? 4.0 / 48_000 : 0)
            XCTAssertEqual(media.audioBlocks.map(\.startFrame), admitted && !cancelled ? [100, 104] : [104])
        }
    }

    func testOpeningAudioReplaysExactMutedChannelsOnceDuringAdmission() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: "A")
        engine.armTeamsOpeningAudio(selection: .allSystemAudio, microphoneUID: "A", includeCaptions: true)
        engine.toggleMicMute()
        for kind in [AudioSourceKind.system, .microphone] {
            source.emit(try block(kind, frame: 200, samples: [0.1, 0.2, 0.3, 0.4]))
        }
        engine.toggleMicMute()
        for kind in [AudioSourceKind.system, .microphone] {
            source.emit(try block(kind, frame: 204, samples: [0.4, 0.3, 0.2, 0.1]))
        }
        var taken: CaptionAudioBlock?
        let subscription = engine.$isRecording.dropFirst().sink { recording in
            if recording { taken = engine.takeOpeningCaptionAudio() }
        }
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: folder,
                                   includeOpeningAudio: { true })
        XCTAssertEqual(taken?.microphone, [0, 0, 0, 0, 0.4, 0.3, 0.2, 0.1])
        XCTAssertEqual(taken?.system, [0.1, 0.2, 0.3, 0.4, 0.4, 0.3, 0.2, 0.1])
        XCTAssertEqual(taken?.microphone.count, coordinator.audioBlocks.first?.left.count)
        XCTAssertNil(engine.takeOpeningCaptionAudio())
        _ = await engine.stop()
        subscription.cancel()
    }

    func testOpeningAudioKeepsOnlyContiguousNewestFrames() {
        let history = TeamsOpeningAudioBuffer(capacity: 5)
        func block(_ start: Int64, _ values: [Float]) -> MixedAudioBlock {
            .init(startFrame: start, left: values, right: values.map { -$0 })
        }
        history.append(block(10, [1, 2, 3]))
        history.append(block(13, [4, 5, 6, 7]))
        XCTAssertEqual(history.snapshot()?.startFrame, 12)
        XCTAssertEqual(history.snapshot()?.left, [3, 4, 5, 6, 7])
        XCTAssertEqual(history.snapshot()?.right, [-3, -4, -5, -6, -7])
        history.append(block(24, [8]))
        XCTAssertEqual(history.snapshot()?.left, [8])
        history.append(block(25, [1, 2, 3, 4, 5, 6]))
        XCTAssertEqual(history.snapshot()?.left, [2, 3, 4, 5, 6])
    }

    #if DEBUG
    func testCaptionControlsKeepRecordingAndDraftAcrossInterruptions() async throws {
        let root = temporaryFolder()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try """
        #!/bin/sh
        echo x >>'\(root.path)/starts'
        n=$(wc -l <'\(root.path)/starts' | tr -d ' ')
        echo '{"ready":true}'
        echo "{\\"confirmed\\":\\"part$n\\"}"
        if [ "$n" -le 2 ]; then echo '{"finished":true}'; exit; fi
        cat >/dev/null
        echo '{"finished":true}'
        """.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker,
                                       preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                       revision: LiveTranscriptRevision { _ in [] })
        addTeardownBlock { @MainActor in captions.shutdown() }
        let (engine, media, source) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        addTeardownBlock { @MainActor in
            if engine.isRecording { _ = await engine.stop() }
        }
        let epoch = engine.currentRecordingEpoch
        captions.setPrivacyMode(false)
        captions.requested = true
        captions.reviewRequested = true
        captions.beginIfRequested(on: engine)
        XCTAssertTrue(captions.reviewSessionEnabled)
        func expect(_ predicate: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            _ = try XCTUnwrap(predicate() ? true : nil, captions.status, line: line)
        }
        try await expect { captions.canRetry && captions.text.hasSuffix("part2") }
        try await pressCaptionButton("caption.retry")
        try await expect { captions.text.hasSuffix("part3") }
        try await pressCaptionButton("caption.pause")
        XCTAssertNil(engine.subtitleAudio)
        XCTAssertEqual(captions.transport, .paused)
        captions.changeLanguage(.english)
        XCTAssertEqual(captions.transport, .paused)
        captions.setWindowExpanded(true, animated: false)
        XCTAssertTrue(captions.windowExpanded)
        try await pressCaptionButton("caption.resume")
        try await expect { captions.transport == .running && captions.text.hasSuffix("part4") }
        try await pressCaptionButton("caption.restart")
        try await expect { captions.text.hasSuffix("part5") }
        try await pressCaptionButton("caption.stop")
        XCTAssertNil(engine.subtitleAudio)
        XCTAssertEqual(captions.transport, .stopped)
        XCTAssertEqual(engine.currentRecordingEpoch, epoch)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(media.finishCount, 0)
        XCTAssertTrue(engine.isRecording)
        captions.resumeCaptions()
        try await expect { captions.text.hasSuffix("part6") }
        _ = await engine.stop()
        XCTAssertEqual(captions.transport, .inactive)
        XCTAssertEqual(media.finishCount, 1)
        let saved = try String(contentsOf: folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName), encoding: .utf8)
        XCTAssertTrue(saved.contains("part1\npart2\npart3\npart4\npart5\npart6"))
        XCTAssertTrue(saved.contains("辨識曾中斷"))
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: folder), .missing)
    }
    #endif

    private func readFinalLive(in folder: URL) throws -> String {
        XCTAssertNil(TranscriptDocumentStore.resolvedURL(in: folder))
        let url = try XCTUnwrap(TranscriptDocumentStore.liveFinalURL(in: folder))
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testInterruptedWorkerRepairsOnlyMissingSpeechBeforePublicationAndKeepsUserEdits() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try """
        #!/bin/sh
        echo '{"ready":true}'
        if [ ! -e '\(root.path)/started' ]; then
          touch '\(root.path)/started'
          echo '{"delta":true,"keepCommitted":0,"appendedCommitted":[{"id":"0:1","speaker":"對方","text":"forty gate"}]}'
          cat >/dev/null
          echo '{"committedChannel":1,"committedThrough":16000}'
          echo '{"delta":true,"keepCommitted":1,"appendedCommitted":[],"pendingRows":[{"id":"20000:1","speaker":"對方","text":"Back"}]}'
          exit 1
        fi
        cat >'\(root.path)/replayed'
        echo '{"delta":true,"keepCommitted":0,"appendedCommitted":[{"id":"20000:1","speaker":"對方","text":"Backfilled"}]}'
        echo '{"finished":true}'
        """.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        defaults.set(true, forKey: "learnLiveCaptionCorrections")
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker, preferences: defaults)
        defer { captions.shutdown() }
        let source = FakeCaptureSource()
        let engine = RecordingEngine(captureSource: source, writerFactory: { _ in FakeWriter() })
        engine.protectTeamsAudio = true
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        let folder = try await engine.start(selection: .application(app), microphoneUID: "A", baseFolder: root)
        captions.requested = true
        captions.beginIfRequested(on: engine)
        for _ in 0..<300 where captions.turns.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try captions.saveLiveWording(id: XCTUnwrap(captions.turns.rows.first).id, text: "FortiGate")
        let samples = [Float](repeating: 0.2, count: 96_000)
        let silence = [Float](repeating: 0, count: samples.count)
        // Exercise the real protected writer and its close-before-repair boundary.
        source.emit(try block(.system, frame: 0, samples: samples))
        source.emit(try block(.microphone, frame: 0, samples: silence))
        await settle()
        captions.addBookmark()
        _ = await engine.stop()
        let raw = try String(contentsOf: folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName), encoding: .utf8)
        XCTAssertTrue(raw.contains("forty gate"))
        XCTAssertTrue(raw.contains("Back"))
        let result = try readFinalLive(in: folder)
        XCTAssertEqual(result, "對方：FortiGate\n對方：Backfilled\n")
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: folder), .completedLive)
        XCTAssertEqual(defaults.string(forKey: "liveCaptionAliases"), "forty gate = FortiGate")
        let replay = try Data(contentsOf: root.appendingPathComponent("replayed"))
        XCTAssertEqual(replay.count, 32_000 * 4)
        XCTAssertTrue(replay.prefix(16_000 * 4).allSatisfy { $0 == 0 })
        XCTAssertTrue(replay.suffix(16_000 * 4).contains { $0 != 0 })
        let timeline = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("caption-timeline.json"))) as? [String:Any]
        let bookmarks = try XCTUnwrap(timeline?["bookmarks"] as? [[String:Any]])
        XCTAssertEqual(bookmarks.first?["seconds"] as? Double, 2)
        let cues = try XCTUnwrap(timeline?["cues"] as? [[String:Any]])
        XCTAssertEqual(cues.compactMap { $0["seconds"] as? Double }, [0, 1.25])
        XCTAssertEqual(cues.compactMap { $0["text"] as? String }, ["FortiGate", "Backfilled"])
        let session = RecordingSession(id: folder, folderURL: folder,
            recordingURL: folder.appendingPathComponent("recording.mp4"), createdAt: Date(),
            duration: 2, fileSize: 0, metadata: .init())
        let playback = await PlaybackTimeline.load(session: session, duration: 2)
        XCTAssertEqual(playback.rows.map(\.seconds), [0, 1.25, 2])
        XCTAssertEqual(playback.active(at: 1.4), 1)
        try "Edited after the call".write(to: folder.appendingPathComponent(TranscriptDocumentStore.editableFileName),
                                            atomically: true, encoding: .utf8)
        let revised = await PlaybackTimeline.load(session: session, duration: 2)
        XCTAssertEqual(revised.plainText, "Edited after the call")
        XCTAssertEqual(revised.rows.map(\.bookmark), [true])
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(TranscriptDocumentStore.liveFinalURL(in: folder)), encoding: .utf8), result)
    }

    func testStopDuringCaptionRecoveryCancelsRestartAndFinalizesPartialDraft() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        let starts = root.appendingPathComponent("starts")
        try """
        #!/bin/sh
        echo x >>'\(starts.path)'
        echo '{"ready":true}'
        echo '{"confirmed":"saved before exit"}'
        exit 1
        """.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker,
                                       preferences: UserDefaults(suiteName: UUID().uuidString)!)
        defer { captions.shutdown() }
        let (engine, _, _) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        let until = ContinuousClock.now + .seconds(3)
        while captions.transport != .recovering && ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(captions.transport, .recovering)
        captions.stopCaptions()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(captions.transport, .stopped)
        XCTAssertEqual(try String(contentsOf: starts, encoding: .utf8), "x\n")
        XCTAssertTrue(engine.isRecording)
        _ = await engine.stop()
        let saved = try readFinalLive(in: folder)
        XCTAssertTrue(saved.contains("saved before exit"))
        XCTAssertTrue(saved.contains("辨識曾中斷"))
    }

    func testCaptionInputDistinguishesZerosFromMissingAudioAndRecoversOnEitherSource() {
        var progress = CaptionWorkerProgress()
        progress.started(at: 0)
        XCTAssertNil(progress.inputWarning(at: 9))
        XCTAssertEqual(progress.inputWarning(at: 10), .noPackets)
        for second in 11...31 {
            progress.input(at: Double(second), hasSignal: false)
            progress.advanced(at: Double(second))
        }
        XCTAssertEqual(progress.inputWarning(at: 31), .bothSilent)
        XCTAssertFalse(progress.isStalled(at: 31))
        progress.input(at: 32, hasSignal: true)
        XCTAssertNil(progress.inputWarning(at: 32))
        XCTAssertEqual(progress.inputWarning(at: 43), .noPackets)
        progress.input(at: 44, hasSignal: false)
        XCTAssertNil(progress.inputWarning(at: 44))
    }

    func testWorkerProgressRequiresFreshInputAndAllowsQuietAudio() {
        var progress = CaptionWorkerProgress()
        for second in 0...70 {
            let now = Double(second)
            progress.input(at: now, hasSignal: false)
            if second.isMultiple(of: 2) { progress.advanced(at: now) }
            XCTAssertFalse(progress.isStalled(at: now))
        }
        XCTAssertFalse(progress.isStalled(at: 200))
        progress.input(at: 201, hasSignal: true)
        XCTAssertFalse(progress.isStalled(at: 201))
        for second in 202...232 { progress.input(at: Double(second), hasSignal: true) }
        XCTAssertTrue(progress.isStalled(at: 232))
    }

    func testAutomaticCaptionWorkerReadsOpeningPCMBeforeLiveAudioAndOnlyThenMarksComplete() async throws {
        for (openingAvailable, earlyLiveAudio) in [(true, false), (false, false), (true, true)] {
            let root = temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            let runtime = try createCaptionRuntime(in: root)
            let worker = runtime.appendingPathComponent("python/bin/python3.12")
            let received = root.appendingPathComponent("received.pcm")
            try """
            #!/bin/sh
            cat >'\(received.path)'
            echo '{"confirmed":"合成字幕","partial":""}'
            echo '{"finished":true}'
            """.write(to: worker, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
            let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker,
                                          preferences: UserDefaults(suiteName: UUID().uuidString)!)
            defer { captions.closeWindow() }
            let (engine, _, source) = coordinatorEngine()
            try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: "A")
            engine.armTeamsOpeningAudio(selection: .allSystemAudio, microphoneUID: "A", includeCaptions: openingAvailable)
            let prefixSystem = Array(repeating: Float(0.5), count: 12)
            let prefixMic = Array(repeating: Float(0.25), count: 12)
            source.emit(try block(.system, frame: 100, samples: prefixSystem))
            source.emit(try block(.microphone, frame: 100, samples: prefixMic))
            let earlySystem = try block(.system, frame: 112, samples: prefixSystem)
            let earlyMic = try block(.microphone, frame: 112, samples: prefixMic)
            let subscription = engine.$isRecording.sink { recording in
                guard recording else { return }
                if earlyLiveAudio {
                    source.emit(earlySystem)
                    source.emit(earlyMic)
                }
                captions.beginIfRequested(on: engine, automaticTeamsCaptions: true)
            }
            defer { subscription.cancel() }
            let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root,
                                                includeOpeningAudio: { true })
            XCTAssertGreaterThan(engine.openingAudioDuration, 0)
            XCTAssertNil(engine.takeOpeningCaptionAudio())
            let liveSystem = Array(repeating: Float(0.125), count: 12)
            let liveMic = Array(repeating: Float(0.375), count: 12)
            let frame: Int64 = earlyLiveAudio ? 124 : 112
            source.emit(try block(.system, frame: frame, samples: liveSystem))
            source.emit(try block(.microphone, frame: frame, samples: liveMic))
            await settle()
            _ = await engine.stop()
            var encoder = CaptionPCMEncoder()
            var expected = Data()
            if openingAvailable { expected += encoder.encode(.init(microphone: prefixMic, system: prefixSystem)) }
            expected += encoder.encode(.init(microphone: liveMic, system: liveSystem))
            XCTAssertEqual(try Data(contentsOf: received), expected)
            XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: folder), openingAvailable && !earlyLiveAudio ? .completedLive : .missing)
            let draft = try readFinalLive(in: folder)
            XCTAssertEqual(draft.contains("錄音開首"), !openingAvailable)
            XCTAssertEqual(draft.contains("辨識曾中斷"), earlyLiveAudio)
            XCTAssertFalse(captions.reviewSessionEnabled)
        }
    }

    func testCaptionFinalizationSavesLateTextBeforeStopReturnsAndIsScopedToOneRecording() async throws {
        let runtimeFolder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: runtimeFolder) }
        let runtime = try createCaptionRuntime(in: runtimeFolder)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try """
        #!/bin/sh
        bytes=$(wc -c)
        [ "$bytes" -gt 0 ] || exit 1
        echo '{"confirmed":"大家早晨","partial":""}'
        echo '{"finished":true}'
        """.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        let (engine, _, source) = coordinatorEngine()
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.requested = true
        captions.beginIfRequested(on: engine)
        source.emit(try block(.system, frame: 0, samples: [0.2, 0.2, 0.2, 0.2]))
        source.emit(try block(.microphone, frame: 0, samples: [0.1, 0.1, 0.1, 0.1]))
        await settle()
        _ = await engine.stop()
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent(TranscriptDocumentStore.liveDraftName), encoding: .utf8), "大家早晨\n")
        XCTAssertEqual(try readFinalLive(in: first), "大家早晨\n")
        let second = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.beginIfRequested(on: engine)
        _ = await engine.stop()
        XCTAssertNil(TranscriptDocumentStore.liveDraftURL(in: second))
    }

    func testLiveEditSurvivesNewCaptionWithoutOverwritingRawSpeechOrCreatingPostCallText() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try #"""
        #!/bin/sh
        printf '%s\n' '{"confirmed":"我：咪高風","partial":"","committedRows":[{"id":"0:0","speaker":"我","text":"咪高風"}]}'
        cat >/dev/null
        printf '%s\n' '{"confirmed":"我：咪高風\n對方：好","partial":"","committedRows":[{"id":"0:0","speaker":"我","text":"咪高風"},{"id":"1000:1","speaker":"對方","text":"好"}]}'
        printf '%s\n' '{"finished":true}'
        """#.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let review = LiveTranscriptRevision { batch in
            XCTAssertTrue(batch.preceding.contains { $0.contains("咪高峰") })
            XCTAssertFalse(batch.preceding.contains { $0.contains("咪高風") })
            XCTAssertEqual(batch.targets.map(\.text), ["好"])
            return batch.targets.map { .init(id: $0.id, text: "好。") }
        }
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker,
                                      preferences: UserDefaults(suiteName: UUID().uuidString)!, revision: review)
        captions.setPrivacyMode(false)
        captions.reviewRequested = true
        let (engine, _, _) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        for _ in 0..<200 where captions.turns.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let row = try XCTUnwrap(captions.turns.rows.first)
        try captions.saveLiveWording(id: row.id, text: "咪高峰")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("Live Transcript - Edited.txt"), encoding: .utf8), "我：咪高峰\n")
        _ = await engine.stop()
        XCTAssertEqual(try readFinalLive(in: folder), "我：咪高峰\n對方：好。\n")
        XCTAssertEqual(review.reviewedText, "我：咪高峰\n對方：好。")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName), encoding: .utf8), "我：咪高風\n對方：好\n")
    }

    func testMeetingSpeakerRenamePersistsBesideOriginalAndPreservesWordResolution() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try #"""
        #!/bin/sh
        printf '%s\n' '{"confirmed":"對方 1：use forty","partial":"","committedRows":[{"id":"turn","speaker":"對方 1","speakerId":"remote-1","text":"use forty"}]}'
        cat >/dev/null
        printf '%s\n' '{"finished":true}'
        """#.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let review = LiveTranscriptRevision(interval: .milliseconds(10)) { batch in
            XCTAssertEqual(batch.targets.map(\.text), ["use forty"])
            return batch.targets.map { .init(id: $0.id, text: "use FortiGate") }
        }
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker,
                                      preferences: UserDefaults(suiteName: UUID().uuidString)!, revision: review)
        captions.setPrivacyMode(false)
        captions.reviewRequested = true
        let (engine, _, _) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while review.reviewedText.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let line = try XCTUnwrap(captions.displayedReviewLines.first)
        let change = try XCTUnwrap(line.parts.first(where: \.isChange))
        try captions.renameSpeaker("remote-1", to: "Alice")
        XCTAssertEqual(captions.displayedReviewLines.first?.id, line.id)
        XCTAssertEqual(captions.displayedReviewLines.first?.prefix, "Alice：")
        try captions.resolveReviewWord(line: line.id, part: change.id, decision: .edit("Fortinet"))
        _ = await engine.stop()
        XCTAssertEqual(try readFinalLive(in: folder), "Alice：use Fortinet\n")
        let raw = folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName)
        XCTAssertEqual(try String(contentsOf: raw, encoding: .utf8), "對方 1：use forty\n")
        let names = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: folder.appendingPathComponent("speakers.json")))
        XCTAssertEqual(names, ["remote-1": "Alice"])
    }

    func testWordEditsDiscardAndDefaultAcceptanceReachFinalTranscriptAndKeepRawDraft() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try #"""
        #!/bin/sh
        printf '%s\n' '{"confirmed":"我：use forty and aruba today","partial":"","committedRows":[{"id":"turn","speaker":"我","text":"use forty and aruba today"}]}'
        cat >/dev/null
        printf '%s\n' '{"finished":true}'
        """#.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let review = LiveTranscriptRevision(interval: .milliseconds(10)) { batch in
            batch.targets.map { .init(id: $0.id, text: "use FortiGate and Aruba tomorrow") }
        }
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker,
                                      preferences: UserDefaults(suiteName: UUID().uuidString)!, revision: review)
        captions.setPrivacyMode(false)
        captions.reviewRequested = true
        let (engine, _, _) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while review.reviewedText.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let line = try XCTUnwrap(review.reviewLines.first)
        let changes = line.parts.filter(\.isChange)
        XCTAssertEqual(changes.count, 3)
        guard changes.count == 3 else { _ = await engine.stop(); return }
        try captions.resolveReviewWord(line: line.id, part: changes[0].id, decision: .edit("Fortinet"))
        try captions.resolveReviewWord(line: line.id, part: changes[1].id, decision: .discard)
        let expected = "我：use Fortinet and aruba tomorrow"
        let file = folder.appendingPathComponent(TranscriptDocumentStore.reviewedDraftName)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), expected)
        _ = await engine.stop()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), expected)
        XCTAssertEqual(try readFinalLive(in: folder), expected + "\n")
        let raw = folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName)
        XCTAssertEqual(try String(contentsOf: raw, encoding: .utf8), "我：use forty and aruba today\n")
    }

    func testSaveCurrentDraftWhileWorkerIsStillFinishing() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try createCaptionRuntime(in: root)
        let worker = runtime.appendingPathComponent("python/bin/python3.12")
        try """
        #!/bin/sh
        echo '{"confirmed":"大家好","partial":"開會"}'
        cat >/dev/null
        exec sleep 30
        """.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let captions = MeetingCaptions(runtimeRoot: runtime, helperScript: worker, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        let (engine, _, _) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        for _ in 0..<200 where captions.text.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(captions.displayedPartial, "開會")
        let stop = Task { await engine.stop() }
        for _ in 0..<200 where !captions.finishingCaptions { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(captions.finishingCaptions)
        captions.saveCurrentDraftNow()
        _ = await stop.value
        XCTAssertFalse(captions.finishingCaptions)
        let saved = try String(contentsOf: folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName), encoding: .utf8)
        XCTAssertTrue(saved.contains("大家好"))
        XCTAssertTrue(saved.contains("開會"))
        XCTAssertTrue(saved.contains("辨識曾中斷"))
    }

    func testWithdrawingPreRecordingCaptionsClearsCloudReviewConsent() {
        let captions = MeetingCaptions(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        captions.requested = true
        captions.reviewRequested = true
        captions.requested = false
        XCTAssertFalse(captions.reviewRequested)
    }

    func testLivePickerContainsOnlyQwenAndMigratesRetiredChoices() {
        XCTAssertEqual(LiveTranscriptEngine.allCases.map(\.rawValue), ["qwenHK", "qwenHK17"])
        for previous in [nil, "google", "whisper", "unknown", "qwenHK17", "qwenHK"] as [String?] {
            let prefs = UserDefaults(suiteName: UUID().uuidString)!
            prefs.set(previous, forKey: "liveTranscriptEngine")
            let captions = MeetingCaptions(preferences: prefs)
            let expected = previous == "qwenHK" ? "qwenHK" : "qwenHK17"
            XCTAssertEqual(captions.selectedEngine.rawValue, expected)
            XCTAssertEqual(prefs.string(forKey: "liveTranscriptEngine"), expected)
        }
    }

    func testCodexReviewSelectionPersistsAndRequiresConsentForItsDestination() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var prepared = [CaptionReviewSource]()
        let captions = MeetingCaptions(runtimeRoot: root, helperScript: nil, preferences: prefs) { source, _ in
            prepared.append(source)
            return { _ in [] }
        }
        defer { captions.closeWindow() }
        XCTAssertEqual(captions.selectedReviewSource, .provider)
        captions.reviewRequested = true
        captions.selectReviewSource(.codex)
        XCTAssertFalse(captions.reviewRequested)
        XCTAssertEqual(MeetingCaptions(preferences: prefs).selectedReviewSource, .codex)

        let (engine, _, _) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        captions.setPrivacyMode(true)
        captions.enableReview()
        XCTAssertTrue(prepared.isEmpty)
        captions.setPrivacyMode(false)
        captions.enableReview()
        XCTAssertEqual(prepared, [.codex])
        captions.selectReviewSource(.provider)
        XCTAssertEqual(captions.selectedReviewSource, .codex)
        XCTAssertTrue(captions.reviewSessionEnabled)
        _ = await engine.stop()
        captions.selectReviewSource(.provider)
        XCTAssertEqual(captions.selectedReviewSource, .provider)
        XCTAssertFalse(captions.reviewRequested)
    }

    func testLocalEngineSelectionIsScopedToOneRecording() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let captions = MeetingCaptions(runtimeRoot: root, helperScript: nil, preferences: prefs)
        XCTAssertEqual(captions.selectedEngine, .qwenHK17)
        captions.selectedEngine = .qwenHK
        let next = MeetingCaptions(runtimeRoot: root, helperScript: nil, preferences: prefs)
        XCTAssertEqual(next.selectedEngine, .qwenHK)
        let (engine, _, _) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        captions.enableDuringRecording(on: engine)
        XCTAssertEqual(captions.activeEngine, .qwenHK)
        captions.selectedEngine = .qwenHK17
        XCTAssertEqual(captions.activeEngine, .qwenHK)
        _ = await engine.stop()
    }

    func testEnableLiveTranscriptDuringRecordingKeepsSessionAndDoesNotArmNextRecording() async throws {
        let (engine, media, source) = coordinatorEngine()
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let captions = MeetingCaptions(runtimeRoot: root, helperScript: nil)
        captions.enableDuringRecording(on: engine)
        XCTAssertFalse(captions.isEnabled(on: engine))
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        source.emit(try block(.system, frame: 0, samples: [0.2, 0.2, 0.2, 0.2]))
        source.emit(try block(.microphone, frame: 0, samples: [0.1, 0.1, 0.1, 0.1]))
        await settle()
        let original = engine.continuitySnapshot
        XCTAssertFalse(captions.isEnabled(on: engine))
        captions.enableDuringRecording(on: engine)
        captions.enableDuringRecording(on: engine)
        XCTAssertTrue(captions.isEnabled(on: engine))
        XCTAssertTrue(captions.canRetry)
        XCTAssertFalse(captions.requested)
        XCTAssertEqual(engine.currentRecordingEpoch, original.recordingEpoch)
        XCTAssertEqual(engine.outputFolder, folder)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertEqual(media.finishCount, 0)
        _ = await engine.stop()
        XCTAssertFalse(captions.isEnabled(on: engine))
        XCTAssertEqual(media.finishCount, 1)
    }

    /// Workstation acceptance test using the installed runtime and a supplied fixture (Cantonese by default).
    func testInstalledCaptionWorkerSavesCantoneseFixture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let clip = env["RECORDER_CAPTION_TEST_WAV"], let helper = env["RECORDER_CAPTION_TEST_HELPER"],
              let expected = env["RECORDER_CAPTION_TEST_EXPECTED"], !expected.isEmpty else {
            throw XCTSkip("Requires a local speech runtime, a 16 kHz mono fixture and its expected phrase.")
        }
        func readSamples(_ path: String) throws -> [Float] {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: Int(buffer.frameLength)))
        }
        let samples = try readSamples(clip)
        let remote = try env["RECORDER_CAPTION_TEST_REMOTE_WAV"].map(readSamples) ?? []
        let source = FakeCaptureSource()
        let engine = RecordingEngine(captureSource: source, writerFactory: { _ in FakeWriter() })
        let fixtureReview = LiveTranscriptRevision { batch in
            batch.targets.map { .init(id: $0.id, text: $0.text) }
        }
        let captions = MeetingCaptions(helperScript: URL(fileURLWithPath: helper),
            preferences: UserDefaults(suiteName: UUID().uuidString)!, revision: fixtureReview)
        if let language = env["RECORDER_CAPTION_TEST_LANGUAGE"] {
            captions.selectedLanguage = try XCTUnwrap(MeetingLanguage(rawValue: language))
        }
        captions.selectedEngine = env["RECORDER_CAPTION_TEST_ENGINE"].flatMap(LiveTranscriptEngine.init(rawValue:)) ?? .qwenHK17
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let preRoll = env["RECORDER_CAPTION_TEST_OPENING_ONLY"] == "1"
        var openingFrames: Int64 = 0
        let silence = Array(repeating: Float.zero, count: 960)
        if preRoll {
            try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: "A")
            engine.armTeamsOpeningAudio(selection: .allSystemAudio, microphoneUID: "A", includeCaptions: true)
            // The entire spoken phrase is before admission. Only silence follows Start.
            for index in stride(from: 0, to: samples.count, by: 320) {
                let mic = (index..<index + 320).flatMap { i in
                    Array(repeating: samples.indices.contains(i) ? samples[i] : 0, count: 3)
                }
                source.emit(try block(.microphone, frame: openingFrames, samples: mic))
                source.emit(try block(.system, frame: openingFrames, samples: silence))
                openingFrames += 960
            }
            await settle()
        }
        let fromStart = env["RECORDER_CAPTION_TEST_FROM_START"] == "1"
        if env["RECORDER_CAPTION_TEST_REVIEW"] == "1" {
            captions.setPrivacyMode(false)
            captions.reviewRequested = true
        }
        if fromStart { captions.requested = true }
        let observation = engine.$isRecording.dropFirst().sink { recording in
            if fromStart && recording { captions.beginIfRequested(on: engine) }
        }
        defer { observation.cancel() }
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root,
                                            includeOpeningAudio: { preRoll })
        if preRoll { XCTAssertGreaterThan(engine.openingAudioDuration, 1.0) }
        source.emit(try block(.system, frame: openingFrames, samples: silence))
        source.emit(try block(.microphone, frame: openingFrames, samples: silence))
        await settle()
        if !fromStart {
            XCTAssertNil(engine.subtitleAudio)
            captions.enableDuringRecording(on: engine)
        }
        XCTAssertEqual(engine.outputFolder, folder)
        // Feed a different phrase into each input. Both travel through the real caption
        // mixer, encoder, engine process, floating window model and recording store.
        let remoteStart = samples.count + 8_000
        let liveMic = preRoll ? [] : samples
        let frames = remote.isEmpty ? liveMic.count : remoteStart + remote.count
        var shown = ""
        var startByRole = [String: Date]()
        var delayByRole = [String: Double]()
        for index in stride(from: 0, to: frames + 32000, by: 320) {
            func channel(_ source: [Float], offset: Int = 0) -> [Float] {
                (index..<index + 320).flatMap { position in
                    Array(repeating: source.indices.contains(position - offset) ? source[position - offset] : 0, count: 3)
                }
            }
            if index == 0 { startByRole["我"] = Date() }
            if !remote.isEmpty && index <= remoteStart && remoteStart < index + 320 { startByRole["對方"] = Date() }
            source.emit(try block(.microphone, frame: openingFrames + Int64(index * 3 + 960), samples: channel(liveMic)))
            source.emit(try block(.system, frame: openingFrames + Int64(index * 3 + 960), samples: channel(remote, offset: remoteStart)))
            try await Task.sleep(for: .milliseconds(20))
            shown = captions.displayedConfirmed + "\n" + captions.displayedPartial
            for (role, start) in startByRole where delayByRole[role] == nil {
                if shown.contains(role + "：") { delayByRole[role] = Date().timeIntervalSince(start) }
            }
        }
        _ = await engine.stop()
        let saved = try String(contentsOf: folder.appendingPathComponent(TranscriptDocumentStore.liveDraftName), encoding: .utf8)
        XCTAssertTrue(saved.contains(expected), "Expected fixture phrase in the saved live draft.")
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: folder),
                       fromStart ? .completedLive : .missing)
        if let otherPhrase = env["RECORDER_CAPTION_TEST_REMOTE_EXPECTED"], !remote.isEmpty {
            for (label, phrase) in [("我：", expected), ("對方：", otherPhrase)] {
                XCTAssertTrue(shown.components(separatedBy: .newlines).contains { $0.hasPrefix(label) && $0.contains(phrase) },
                              "Missing live labelled phrase: " + shown)
                XCTAssertTrue(saved.components(separatedBy: .newlines).contains { $0.hasPrefix(label) && $0.contains(phrase) },
                              "Missing saved labelled phrase: " + saved)
            }
            print("Two-source fixture before Stop: " + shown + " | input-to-first-caption " + String(describing: delayByRole))
        }
        XCTAssertEqual(try readFinalLive(in: folder), saved)
        XCTAssertEqual(captions.status, "Live draft saved with recording")
        if env["RECORDER_CAPTION_TEST_REVIEW"] == "1" {
            let reviewed = try String(contentsOf: XCTUnwrap(TranscriptDocumentStore.reviewedDraftURL(in: folder)), encoding: .utf8)
            XCTAssertFalse(captions.revision.hasUnreviewedText, captions.revision.status)
            XCTAssertTrue(reviewed.hasPrefix("我："))
            XCTAssertTrue(reviewed.contains("\n對方："))
            XCTAssertFalse(reviewed.isEmpty)
        }

    }

    func testSubtitleFeedSeparatesBothSourcesAndHonorsMuteWhileRecordingStaysMixed() async throws {
        let (engine, writer, source) = coordinatorEngine()
        XCTAssertNil(engine.subtitleAudio)
        var observed = [CaptionAudioBlock]()
        engine.subtitleAudio = { observed.append($0) }
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        for frame: Int64 in [0, 4] {
            if frame == 4 { engine.toggleMicMute() }
            source.emit(try block(.system, frame: frame, samples: [0.25, 0.25, 0, 0]))
            source.emit(try block(.microphone, frame: frame, samples: [0, 0, 0.5, 0.5]))
            await settle()
        }
        _ = await engine.stop()
        XCTAssertEqual(observed.flatMap(\.microphone), [0, 0, 0.5, 0.5, 0, 0, 0, 0])
        XCTAssertEqual(observed.flatMap(\.system), [0.25, 0.25, 0, 0, 0.25, 0.25, 0, 0])
        XCTAssertEqual(writer.audioBlocks.flatMap(\.left), [0.12, 0.12, 0.24, 0.24, 0.12, 0.12, 0, 0])
    }

    func testLiveMicrophoneSwitchSuccessPreservesRecordingContinuityAndDoesNotRestartSource() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        let before = engine.continuitySnapshot
        engine.toggleMicMute()

        let outcome = await engine.switchMicrophone(to: "B")

        XCTAssertEqual(outcome, .switched(previousUID: "A", currentUID: "B"))
        XCTAssertEqual(engine.continuitySnapshot.sourceSessionID, before.sourceSessionID)
        XCTAssertEqual(engine.continuitySnapshot.recordingEpoch, before.recordingEpoch)
        XCTAssertEqual(engine.continuitySnapshot.recordingURL, before.recordingURL)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertEqual(coordinator.finishCount, 0)
        XCTAssertTrue(engine.micMuted)
        XCTAssertEqual(engine.continuitySnapshot.microphoneUID, "B")
        _ = await engine.stop()
    }

    func testMicrophoneAToBToAKeepsOneRecordingAndWritesAudioWhileSwitchIsPending() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        let before = engine.continuitySnapshot
        source.pauseMicrophoneSwitch = true
        let toB = Task { await engine.switchMicrophone(to: "B") }
        await waitUntil { source.microphoneSwitchCount == 1 }
        source.emit(try block(.system, frame: 0, samples: [0.1, 0.1, 0.1, 0.1]))
        source.emit(try block(.microphone, frame: 0, samples: [0.2, 0.2, 0.2, 0.2]))
        await settle()
        XCTAssertFalse(coordinator.audioBlocks.isEmpty)
        source.completeNextMicrophoneSwitch(with: .switched(previousUID: "A", currentUID: "B"))
        let b = await toB.value
        XCTAssertEqual(b, .switched(previousUID: "A", currentUID: "B"))
        source.pauseMicrophoneSwitch = false
        let a = await engine.switchMicrophone(to: "A")
        XCTAssertEqual(a, .switched(previousUID: "B", currentUID: "A"))
        XCTAssertEqual(engine.continuitySnapshot.recordingURL, before.recordingURL)
        XCTAssertEqual(engine.continuitySnapshot.recordingEpoch, before.recordingEpoch)
        XCTAssertEqual(engine.continuitySnapshot.sourceSessionID, before.sourceSessionID)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertEqual(coordinator.finishCount, 0)
        _ = await engine.stop()
        XCTAssertEqual(coordinator.finishCount, 1)
    }

    func testLiveMicrophoneSwitchFailureLeavesOldActiveUIDAndRecordingRunning() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        source.microphoneSwitchOutcome = .failed(requestedUID: "B", message: "configuration failed")

        let outcome = await engine.switchMicrophone(to: "B")

        XCTAssertEqual(outcome, .failed(requestedUID: "B", message: "configuration failed"))
        XCTAssertEqual(engine.continuitySnapshot.microphoneUID, "A")
        XCTAssertTrue(engine.isRecording)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertEqual(coordinator.finishCount, 0)
        _ = await engine.stop()
    }

    func testOverlappingLiveMicrophoneSwitchAcceptsOnlyLatestGeneration() async throws {
        let (engine, _, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        source.pauseMicrophoneSwitch = true

        let first = Task { await engine.switchMicrophone(to: "B") }
        await waitUntil { source.microphoneSwitchCount == 1 }
        let second = Task { await engine.switchMicrophone(to: "C") }
        await settle()
        source.pauseMicrophoneSwitch = false
        source.completeNextMicrophoneSwitch(with: .switched(previousUID: "A", currentUID: "B"))
        await waitUntil { source.microphoneSwitchCount == 2 }

        let firstOutcome = await first.value
        let secondOutcome = await second.value
        XCTAssertEqual(firstOutcome, .superseded(requestedUID: "B"))
        XCTAssertEqual(secondOutcome, .switched(previousUID: "B", currentUID: "C"))
        XCTAssertEqual(engine.continuitySnapshot.microphoneUID, "C")
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        _ = await engine.stop()
    }

    func testOverlappingLiveMicrophoneSwitchSerializesSourceOperationsAndLetsLatestWin() async throws {
        let (engine, _, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        source.pauseMicrophoneSwitch = true

        let first = Task { await engine.switchMicrophone(to: "B") }
        await waitUntil { source.microphoneSwitchCount == 1 }
        let second = Task { await engine.switchMicrophone(to: "C") }
        await Task.yield()

        XCTAssertEqual(source.maximumConcurrentMicrophoneSwitches, 1)
        XCTAssertEqual(source.microphoneSwitchCount, 1)
        source.pauseMicrophoneSwitch = false
        source.completeNextMicrophoneSwitch(with: .switched(previousUID: "A", currentUID: "B"))
        await waitUntil { source.microphoneSwitchCount == 2 }
        XCTAssertEqual(source.maximumConcurrentMicrophoneSwitches, 1)
        XCTAssertEqual(source.microphoneSwitchCount, 2)

        let firstOutcome = await first.value
        let secondOutcome = await second.value
        XCTAssertEqual(firstOutcome, .superseded(requestedUID: "B"))
        XCTAssertEqual(secondOutcome, .switched(previousUID: "B", currentUID: "C"))
        XCTAssertEqual(engine.continuitySnapshot.microphoneUID, "C")
        _ = await engine.stop()
    }

    func testQueuedFailureRetainsTheActualPreviouslySwitchedMicrophone() async throws {
        let (engine, _, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        source.pauseMicrophoneSwitch = true
        let first = Task { await engine.switchMicrophone(to: "B") }
        await waitUntil { source.microphoneSwitchCount == 1 }
        let second = Task { await engine.switchMicrophone(to: "C") }
        await settle()
        source.microphoneSwitchOutcome = .failed(requestedUID: "C", message: "failed")
        source.pauseMicrophoneSwitch = false
        source.completeNextMicrophoneSwitch(with: .switched(previousUID: "A", currentUID: "B"))
        _ = await first.value
        _ = await second.value
        XCTAssertEqual(engine.continuitySnapshot.microphoneUID, "B")
        XCTAssertTrue(engine.isRecording)
        _ = await engine.stop()
    }

    func testUncertainMicrophoneClearsIdentityAndAllowsRetryOfPreviousDevice() async throws {
        let (engine, _, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        source.microphoneSwitchOutcome = .configurationUncertain(requestedUID: "B")
        _ = await engine.switchMicrophone(to: "B")
        XCTAssertNil(engine.continuitySnapshot.microphoneUID)
        XCTAssertTrue(engine.isRecording)
        source.microphoneSwitchOutcome = .switched(previousUID: nil, currentUID: "A")
        _ = await engine.switchMicrophone(to: "A")
        XCTAssertEqual(source.microphoneSwitchCount, 2)
        XCTAssertEqual(engine.continuitySnapshot.microphoneUID, "A")
        _ = await engine.stop()
    }

    func testStopWinsOverLateLiveMicrophoneSwitchCompletion() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: temporaryFolder())
        source.pauseMicrophoneSwitch = true
        let switchTask = Task { await engine.switchMicrophone(to: "B") }
        await waitUntil { source.microphoneSwitchCount == 1 }

        let stopTask = Task { await engine.stop() }
        await settle()
        source.completeNextMicrophoneSwitch(with: .switched(previousUID: "A", currentUID: "B"))
        _ = await stopTask.value

        let switchOutcome = await switchTask.value
        XCTAssertEqual(switchOutcome, .superseded(requestedUID: "B"))
        XCTAssertFalse(engine.isRecording)
        XCTAssertNil(engine.continuitySnapshot.microphoneUID)
        XCTAssertEqual(coordinator.finishCount, 1)
    }

    // Coordinator-path regression matrix. Every test emits a real frame or event.
    func testSequentialRecordingsWithSameTimestampUseDistinctPendingSessionFolders() async throws {
        let source = FakeCaptureSource()
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let engine = RecordingEngine(
            captureSource: source,
            coordinatorFactory: { _, _, _, _, _ in FakeMediaCoordinator() },
            mixerBlockFrames: 4,
            sessionDateProvider: { fixedDate }
        )
        let base = temporaryFolder()

        let firstFolder = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: base
        )
        _ = await engine.stop()
        let secondFolder = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: base
        )

        XCTAssertNotEqual(firstFolder, secondFolder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondFolder.path))
        _ = await engine.stop()
    }

    func testNewRecordingSessionFolderIsOwnerOnly() async throws {
        let (engine, _, _) = coordinatorEngine()
        let folder = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        let permissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        ).intValue

        XCTAssertEqual(permissions & 0o777, 0o700)
        _ = await engine.stop()
    }

    func testNewRecordingRequestsPartialMP4AndAudioBackupURLs() async throws {
        let (engine, coordinator, _) = coordinatorEngine()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        XCTAssertEqual(coordinator.outputs, RecordingOutputURLs(folder: folder))
        XCTAssertEqual(coordinator.pixelFormat, kCVPixelFormatType_32BGRA)
        _ = await engine.stop()
    }

    func testClippingEventCount() async throws {
        let (engine, _, source) = coordinatorEngine()
        let firstFolder = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        let firstEpoch = try XCTUnwrap(engine.currentRecordingEpoch)

        source.emit(try block(.microphone, frame: 0, samples: [1, 1]))
        source.emit(try block(.microphone, frame: 2, samples: [0.25, 0.25]))
        source.emit(try block(.microphone, frame: 4, samples: [1, 1]))
        source.emit(try block(.microphone, frame: 6, samples: [1, 1]))
        await settle()
        XCTAssertEqual(engine.clippingEventCount, 3)

        _ = await engine.stop()
        XCTAssertNil(engine.currentRecordingEpoch)

        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: firstFolder.deletingLastPathComponent()
        )
        XCTAssertNotEqual(engine.currentRecordingEpoch, firstEpoch)
        XCTAssertEqual(engine.clippingEventCount, 0)

        source.emit(try block(.microphone, frame: 0, samples: [0.25, 0.25]))
        await settle()
        XCTAssertEqual(engine.clippingEventCount, 0)
        _ = await engine.stop()
    }

    func testEveryNewRecordingResetsScreenIntentToOff() async throws {
        let (engine, _, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 1)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        assertAwaitingFrames(engine.meetingScreenCaptureState, identity: source.windows[0].identity)
        _ = await engine.stop()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        _ = await engine.stop()
    }

    func testLocalTeamsRefreshReturnsResolverOutcome() async {
        let (engine, _, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 77)]

        let outcome = await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            mode: .localDetection,
            manualOverride: nil
        )

        guard case .resolved(.ready(let match), _, _) = outcome else {
            return XCTFail("Expected a resolved local Teams window")
        }
        XCTAssertEqual(match.window.identity, source.windows[0].identity)
    }

    func testFailedTeamsWindowInventoryReturnsUnknown() async {
        let (engine, _, source) = coordinatorEngine()
        source.teamsWindowRefreshError = TestError.failed

        let outcome = await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            mode: .localDetection,
            manualOverride: nil
        )

        XCTAssertEqual(outcome, .unknown)
    }

    func testVideoCallbackNeverUsesMixedAudioWriterPath() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.emit(video: try videoFrame(seconds: 0))
        XCTAssertEqual(coordinator.videoFrames.count, 1)
        XCTAssertTrue(coordinator.audioBlocks.isEmpty)
        _ = await engine.stop()
    }

    func testVideoIngressRejectsMonitoringAndStaleRecordingEpochFrames() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: nil)
        source.emit(video: try videoFrame(seconds: 0))
        XCTAssertTrue(coordinator.videoFrames.isEmpty)
        await engine.stopMonitoring()
        try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: nil)
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.emit(video: try videoFrame(seconds: 1))
        source.emitOldVideo(0, frame: try videoFrame(seconds: 2))
        XCTAssertEqual(coordinator.videoFrames.count, 1)
        _ = await engine.stop()
    }

    func testAudioMixAndDeliveryRunOnCapturePathWithoutMainActorHop() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        let system = try block(.system, frame: 0, samples: [0.25, 0.25, 0, 0])
        let mic = try block(.microphone, frame: 0, samples: [0, 0, 0.5, 0.5])
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                source.emit(system)
                source.emit(mic)
                continuation.resume()
            }
        }
        _ = await engine.stop()
        XCTAssertEqual(coordinator.enqueueAudioOnMainThread, [false])
        XCTAssertEqual(coordinator.audioBlocks.first?.left, [0.12, 0.12, 0.24, 0.24])
    }

    func testVideoIngressForwardsWithoutMainActorHop() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await source.emitVideoOnBackground(try videoFrame(seconds: 0))
        XCTAssertEqual(coordinator.videoFrames.count, 1)
        XCTAssertEqual(coordinator.enqueueVideoOnMainActor, [false])
        _ = await engine.stop()
    }

    func testThumbnailUsesRecordedFrameAndClearsWhenDisabled() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 11)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        let original = try videoFrame(seconds: 0)
        let frame = ScreenVideoFrame(pixelBuffer: original.pixelBuffer, sourcePTS: original.sourcePTS,
                                     status: .complete, filterRevision: try XCTUnwrap(coordinator.screenRequests.last?.revision))
        source.emit(video: frame)
        for _ in 0..<100 {
            if engine.screenThumbnail != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(engine.screenThumbnail)
        XCTAssertEqual(coordinator.videoFrames.count, 1)
        XCTAssertEqual(source.startCount, 1)
        await engine.setScreenCaptureRequested(false)
        XCTAssertNil(engine.screenThumbnail)
        source.emit(video: frame)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(engine.screenThumbnail)
        _ = await engine.stop()
    }

    func testEnableScreenUpdatesFilterWithoutRestartingSourceOrWriter() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 11)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        let session = engine.continuitySnapshot
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(coordinator.finishCount, 0)
        XCTAssertEqual(source.videoTargets.last, source.windows[0].identity)
        XCTAssertEqual(coordinator.screenRequests.last?.requested, true)
        XCTAssertEqual(engine.continuitySnapshot.recordingEpoch, session.recordingEpoch)
        _ = await engine.stop()
    }

    func testSuccessfulFilterUpdateWaitsForAcceptedFrameBeforeCapturing() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 13)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let revision = try XCTUnwrap(source.videoRevisions.last)

        assertAwaitingFrames(engine.meetingScreenCaptureState, identity: source.windows[0].identity)
        coordinator.emitCurrent(
            .sourceRecovered,
            filterRevision: revision,
            acceptedFrameRevision: revision
        )
        await settle()

        assertScreenState(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity,
            capturing: true
        )
        _ = await engine.stop()
    }

    func testDisableScreenKeepsAudioAndReturnsToApplicationFilter() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 12)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        await engine.setScreenCaptureRequested(false)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertNil(source.videoTargets.last!)
        XCTAssertEqual(coordinator.screenRequests.last?.requested, false)
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        _ = await engine.stop()
    }

    func testWindowReplacementPreservesSessionEpochAndMute() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 21)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        let before = engine.continuitySnapshot
        engine.toggleMicMute()
        source.windows = [teamsWindow(id: 22)]
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        XCTAssertEqual(engine.continuitySnapshot.recordingEpoch, before.recordingEpoch)
        XCTAssertTrue(engine.micMuted)
        XCTAssertEqual(source.videoTargets.last!, source.windows[0].identity)
        XCTAssertEqual(coordinator.finishCount, 0)
        _ = await engine.stop()
    }

    func testScreenFailureDoesNotDisconnectSystemOrMicrophone() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.emit(event: .screenCaptureFailed)
        await settle()
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        XCTAssertEqual(coordinator.screenUnavailableCount, 1)
        XCTAssertEqual(engine.meetingScreenCaptureState, .failed("Screen frame capture unavailable"))
        let result = await engine.stop()
        XCTAssertEqual(result?.health.videoFilterFailures, 1)
    }

    func testScreenTargetLostClosesIntervalAndShowsWaitingWithoutDisconnectingAudio() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 30)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)

        source.emit(event: .screenTargetLost(try XCTUnwrap(source.videoRevisions.last)))
        await settle()

        XCTAssertEqual(coordinator.screenUnavailableCount, 1)
        assertTargetLost(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity
        )
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [1, 1, 1, 1]))
        await settle()
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        XCTAssertFalse(coordinator.audioBlocks.isEmpty)
        _ = await engine.stop()
    }

    func testAutomaticTargetLossKeepsReconnectingAcrossEmptyRefresh() async throws {
        let (engine, _, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 37)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let revision = try XCTUnwrap(source.videoRevisions.last)
        source.emit(event: .screenTargetLost(revision))
        await settle()

        source.windows = []
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )

        assertTargetLost(engine.meetingScreenCaptureState, identity: teamsWindow(id: 37).identity)
        XCTAssertTrue(engine.isSystemCaptureConnected)
        _ = await engine.stop()
    }

    func testUnavailableScreenFrameClosesIntervalAndShowsWaitingWithoutDisconnectingAudio() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 31)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)

        source.emit(event: .screenFrameUnavailable(try XCTUnwrap(source.videoRevisions.last)))
        await settle()

        XCTAssertEqual(coordinator.screenUnavailableCount, 1)
        assertFrameUnavailable(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity
        )
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        _ = await engine.stop()
    }

    func testStaleTargetLostFromOldRevisionCannotDemoteReplacement() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 35)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let oldRevision = try XCTUnwrap(source.videoRevisions.last)

        source.windows = [teamsWindow(id: 36)]
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        source.emit(event: .screenTargetLost(oldRevision))
        await settle()

        XCTAssertEqual(coordinator.screenUnavailableCount, 0)
        assertAwaitingFrames(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity
        )
        XCTAssertNil(engine.captureStatus)
        XCTAssertTrue(engine.isSystemCaptureConnected)
        _ = await engine.stop()
    }

    func testOldTargetLossAfterFallbackCannotOverrideAmbiguousWaiting() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 40)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let oldRevision = try XCTUnwrap(source.videoRevisions.last)

        source.windows = [
            teamsWindow(id: 41),
            teamsWindow(id: 42)
        ]
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        guard case let .waiting(candidates) = engine.meetingScreenCaptureState else {
            return XCTFail("Expected ambiguous waiting state")
        }
        XCTAssertEqual(candidates.count, 2)

        source.emit(event: .screenTargetLost(oldRevision))
        await settle()

        XCTAssertEqual(engine.meetingScreenCaptureState, .waiting(candidates))
        XCTAssertEqual(coordinator.screenUnavailableCount, 0)
        XCTAssertNil(engine.captureStatus)
        _ = await engine.stop()
    }

    func testUnavailableScreenFrameFromDisabledCaptureIsIgnored() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 32)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let oldRevision = try XCTUnwrap(source.videoRevisions.last)

        await engine.setScreenCaptureRequested(false)
        source.emit(event: .screenFrameUnavailable(oldRevision))
        await settle()

        XCTAssertEqual(coordinator.screenUnavailableCount, 0)
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        XCTAssertNil(engine.captureStatus)
        _ = await engine.stop()
    }

    func testUnavailableScreenFrameFromOldWindowRevisionIsIgnored() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 33)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let oldRevision = try XCTUnwrap(source.videoRevisions.last)

        source.windows = [teamsWindow(id: 34)]
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        source.emit(event: .screenFrameUnavailable(oldRevision))
        await settle()

        XCTAssertEqual(coordinator.screenUnavailableCount, 0)
        assertAwaitingFrames(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity
        )
        XCTAssertNil(engine.captureStatus)
        _ = await engine.stop()
    }

    func testScreenCaptureFailureRemainsFailedWhenCoordinatorThenStalls() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())

        source.emit(event: .screenCaptureFailed)
        await settle()
        coordinator.emitCurrent(.sourceStalled)
        await settle()

        XCTAssertEqual(engine.meetingScreenCaptureState, .failed("Screen frame capture unavailable"))
        let result = await engine.stop()
        XCTAssertEqual(result?.health.videoFilterFailures, 1)
    }

    func testVideoStallShowsWaitingWithoutDisconnectingAudio() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 31)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        coordinator.emitCurrent(
            .sourceStalled,
            filterRevision: try XCTUnwrap(source.videoRevisions.last)
        )
        await settle()
        assertFrameUnavailable(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity
        )
        XCTAssertTrue(engine.isSystemCaptureConnected)
        _ = await engine.stop()
    }

    func testRecoveredVideoReturnsToCapturingState() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 32)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        let revision = try XCTUnwrap(source.videoRevisions.last)
        coordinator.emitCurrent(.sourceStalled, filterRevision: revision)
        coordinator.emitCurrent(
            .sourceRecovered,
            filterRevision: revision,
            acceptedFrameRevision: revision
        )
        await settle()
        assertScreenState(engine.meetingScreenCaptureState, identity: source.windows[0].identity, capturing: true)
        _ = await engine.stop()
    }

    func testStaleRecoveryFromOldRevisionCannotCaptureReplacement() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 38)]
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await engine.setScreenCaptureRequested(true)
        let oldRevision = try XCTUnwrap(source.videoRevisions.last)

        source.windows = [teamsWindow(id: 39)]
        await engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        coordinator.emitCurrent(
            .sourceRecovered,
            filterRevision: oldRevision,
            acceptedFrameRevision: oldRevision
        )
        await settle()

        assertAwaitingFrames(
            engine.meetingScreenCaptureState,
            identity: source.windows[0].identity
        )
        _ = await engine.stop()
    }

    func testMuxFailureShowsScreenFailureWhileSafetyAudioContinues() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        coordinator.emitCurrent(.muxFailed("mux"))
        await settle()
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [0, 0, 0, 0]))
        await settle()
        XCTAssertEqual(engine.meetingScreenCaptureState, .failed("mux"))
        XCTAssertTrue(engine.isRecording)
        XCTAssertFalse(coordinator.audioBlocks.isEmpty)
        _ = await engine.stop()
    }

    func testMuxFallbackEventAndOutcomeFailureAreCountedOnce() async throws {
        let (engine, coordinator, _) = coordinatorEngine()
        coordinator.outcome = .init(
            finalURL: URL(fileURLWithPath: "/tmp/recording.m4a"), mediaKind: .audio,
            screenIntervals: [], capturedWindow: nil, recoveryState: .videoLostAudioPreserved,
            videoDroppedFrames: 0, videoFailureDescription: "mux unavailable", safetyCleanupDiagnostic: nil
        )
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        coordinator.emitCurrent(.muxFailed("mux unavailable"))
        await settle()

        let result = await engine.stop()
        XCTAssertEqual(result?.health.muxFallbackEvents, 1)
        XCTAssertEqual(result?.warning, "mux unavailable")
    }

    func testDelayedVideoEventFromPriorEpochCannotChangeNewRecordingState() async throws {
        let source = FakeCaptureSource()
        let first = FakeMediaCoordinator()
        let second = FakeMediaCoordinator()
        var coordinators = [first, second]
        let engine = RecordingEngine(captureSource: source, coordinatorFactory: { outputs, id, epoch, revision, format in
            let coordinator = coordinators.removeFirst()
            coordinator.configure(outputs: outputs, sourceSessionID: id, epoch: epoch, revision: revision, pixelFormat: format)
            return coordinator
        }, mixerBlockFrames: 4)
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        _ = await engine.stop()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        first.emitCurrent(.muxFailed("old"))
        await settle()
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        _ = await engine.stop()
    }

    func testStopDrainsCallbacksFlushesMixerThenFinalizesCoordinator() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        coordinator.blockVideoEnqueue = true
        let frame = try videoFrame(seconds: 0)
        let emission = Task.detached { [source] in
            await source.emitVideoOnBackground(frame)
        }
        await coordinator.waitForVideoEnqueueStart()
        let stop = Task { await engine.stop() }
        await waitUntil { source.stopCount == 1 }
        XCTAssertEqual(coordinator.finishCount, 0)
        coordinator.releaseBlockedVideoEnqueue()
        _ = await emission.value
        _ = await stop.value
        XCTAssertEqual(coordinator.finishCount, 1)
        XCTAssertFalse(coordinator.videoFrames.isEmpty)
        XCTAssertEqual(coordinator.handlerInstallCount, 2)
        let finalVideoIndex = try XCTUnwrap(coordinator.events.lastIndex(of: "video"))
        let finishIndex = try XCTUnwrap(coordinator.events.firstIndex(of: "finish"))
        let handlerClearIndex = try XCTUnwrap(coordinator.events.firstIndex(of: "handler-clear"))
        XCTAssertLessThan(finalVideoIndex, finishIndex)
        XCTAssertLessThan(finishIndex, handlerClearIndex)
        XCTAssertEqual(coordinator.events.last, "handler-clear")
    }

    func testStaleEnableCompletionAfterStopCannotEnableScreenForNewSession() async throws {
        let source = FakeCaptureSource()
        let first = FakeMediaCoordinator()
        let second = FakeMediaCoordinator()
        var coordinators = [first, second]
        let engine = RecordingEngine(captureSource: source, coordinatorFactory: { outputs, id, epoch, revision, format in
            let coordinator = coordinators.removeFirst()
            coordinator.configure(outputs: outputs, sourceSessionID: id, epoch: epoch, revision: revision, pixelFormat: format)
            return coordinator
        }, mixerBlockFrames: 4)
        source.windows = [teamsWindow(id: 71)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        source.pauseVideoTargetUpdates = true
        async let enable: Void = engine.setScreenCaptureRequested(true)
        await waitUntil { source.videoTargets.count == 1 }
        _ = await engine.stop()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.completeNextVideoTarget()
        await enable
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        XCTAssertTrue(second.screenRequests.isEmpty)
        _ = await engine.stop()
    }

    func testStaleDisableFailureAfterNewSessionCannotReplaceOffState() async throws {
        let source = FakeCaptureSource()
        let first = FakeMediaCoordinator()
        let second = FakeMediaCoordinator()
        var coordinators = [first, second]
        let engine = RecordingEngine(captureSource: source, coordinatorFactory: { outputs, id, epoch, revision, format in
            let coordinator = coordinators.removeFirst()
            coordinator.configure(outputs: outputs, sourceSessionID: id, epoch: epoch, revision: revision, pixelFormat: format)
            return coordinator
        }, mixerBlockFrames: 4)
        source.windows = [teamsWindow(id: 72)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        source.pauseVideoTargetUpdates = true
        async let disable: Void = engine.setScreenCaptureRequested(false)
        await waitUntil { source.videoTargets.count == 2 }
        _ = await engine.stop()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.failNextVideoTarget(TestError.failed)
        await disable
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        XCTAssertTrue(second.screenRequests.isEmpty)
        _ = await engine.stop()
    }

    func testStaleWindowRefreshCompletionCannotApplyOldWindowRevision() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        source.windows = [teamsWindow(id: 73)]
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        await engine.refreshTeamsWindows(selectedTeamsProcessID: teamsProcessID, meetingActive: true, manualOverride: nil)
        await engine.setScreenCaptureRequested(true)
        source.pauseVideoTargetUpdates = true
        source.windows = [teamsWindow(id: 74)]
        async let refresh: Void = engine.refreshTeamsWindows(
            selectedTeamsProcessID: teamsProcessID,
            meetingActive: true,
            manualOverride: nil
        )
        await waitUntil { source.videoTargets.count == 2 }
        async let disable: Void = engine.setScreenCaptureRequested(false)
        await waitUntil { source.videoTargets.count == 3 }
        source.completeNextVideoTarget()
        source.completeNextVideoTarget()
        await refresh
        await disable
        XCTAssertEqual(engine.meetingScreenCaptureState, .off)
        XCTAssertEqual(coordinator.screenRequests.filter(\.requested).count, 1)
        _ = await engine.stop()
    }

    func testFallbackResultReturnsRecordingM4AAndRecoveryState() async throws {
        let (engine, coordinator, _) = coordinatorEngine()
        coordinator.outcome = .init(finalURL: URL(fileURLWithPath: "/tmp/recording.m4a"), mediaKind: .audio, screenIntervals: [], capturedWindow: nil, recoveryState: .videoLostAudioPreserved, videoDroppedFrames: 0, videoFailureDescription: nil, safetyCleanupDiagnostic: nil)
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        let result = await engine.stop()
        XCTAssertEqual(result?.recordingURL.lastPathComponent, "recording.m4a")
        XCTAssertEqual(result?.recoveryState, .videoLostAudioPreserved)
    }

    func testInvalidVideoTimestampIsCountedOnlyForActiveRecording() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.emit(video: try videoFrame(seconds: 0, valid: false))
        source.emit(video: try videoFrame(seconds: 1))
        let result = await engine.stop()
        XCTAssertEqual(coordinator.videoFrames.count, 1)
        XCTAssertEqual(result?.health.videoInvalidTimestamps, 1)
    }

    func testOutcomeDroppedFramesMergeWithoutDuplicatingEventCount() async throws {
        let (engine, coordinator, _) = coordinatorEngine()
        coordinator.outcome = .init(
            finalURL: URL(fileURLWithPath: "/tmp/recording.mp4"), mediaKind: .video,
            screenIntervals: [], capturedWindow: nil, recoveryState: .none,
            videoDroppedFrames: 3, videoFailureDescription: nil, safetyCleanupDiagnostic: nil
        )
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        coordinator.emitCurrent(.droppedFrames(3))
        await settle()
        let result = await engine.stop()
        XCTAssertEqual(result?.health.videoDroppedFrames, 3)
    }

    func testCumulativeDroppedFrameEventsAreNotAddedTogether() async throws {
        let (engine, coordinator, _) = coordinatorEngine()
        coordinator.outcome = .init(
            finalURL: URL(fileURLWithPath: "/tmp/recording.mp4"), mediaKind: .video,
            screenIntervals: [], capturedWindow: nil, recoveryState: .none,
            videoDroppedFrames: 3, videoFailureDescription: nil, safetyCleanupDiagnostic: nil
        )
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        coordinator.emitCurrent(.droppedFrames(1))
        coordinator.emitCurrent(.droppedFrames(2))
        coordinator.emitCurrent(.droppedFrames(3))
        await settle()

        let result = await engine.stop()
        XCTAssertEqual(result?.health.videoDroppedFrames, 3)
    }

    func testCoordinatorFactoryTakesPrecedenceOverLegacyWriterFactory() async throws {
        let source = FakeCaptureSource()
        let coordinator = FakeMediaCoordinator()
        let writer = FakeWriter()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in writer },
            coordinatorFactory: { outputs, sessionID, epoch, revision, pixelFormat in
                coordinator.configure(outputs: outputs, sourceSessionID: sessionID, epoch: epoch, revision: revision, pixelFormat: pixelFormat)
                return coordinator
            },
            mixerBlockFrames: 4
        )
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [0, 0, 0, 0]))
        await settle()
        XCTAssertFalse(coordinator.audioBlocks.isEmpty)
        XCTAssertTrue(writer.blocks.isEmpty)
        _ = await engine.stop()
    }

    func testTerminalSourceEventFinalizesCoordinatorExactlyOnce() async throws {
        let (engine, coordinator, source) = coordinatorEngine()
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        source.emit(event: .streamStoppedBySystem)
        await waitUntil { !engine.isRecording }
        XCTAssertEqual(coordinator.finishCount, 1)
        XCTAssertEqual(coordinator.events.filter { $0 == "finish" }.count, 1)
    }

    func testCoordinatorCreationFailureStopsSourceAndLeavesNoLiveRecording() async throws {
        let source = FakeCaptureSource()
        let engine = RecordingEngine(
            captureSource: source,
            coordinatorFactory: { _, _, _, _, _ in throw TestError.failed },
            mixerBlockFrames: 4
        )
        do {
            _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
            XCTFail("Expected coordinator creation failure")
        } catch {
            XCTAssertEqual(source.stopCount, 1)
            XCTAssertFalse(engine.isRecording)
            XCTAssertFalse(engine.isMonitoring)
        }
    }

    func testPendingSessionCreationFailureStopsCaptureAndPreservesExistingDirectory() async throws {
        let source = FakeCaptureSource()
        let engine = RecordingEngine(captureSource: source, mixerBlockFrames: 4)
        let base = temporaryFolder()
        let existing = base.appendingPathComponent("existing-session", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let sentinel = existing.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)

        do {
            _ = try await engine.start(
                selection: .allSystemAudio,
                microphoneUID: nil,
                baseFolder: base,
                folderPrefix: "invalid\\name"
            )
            XCTFail("Expected pending session creation failure")
        } catch RecordingEngineError.cannotCreateFolder {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(source.stopCount, 1)
        XCTAssertFalse(engine.isMonitoring)
        XCTAssertFalse(engine.isRecording)
        XCTAssertNil(engine.captureConnectionSnapshot.sourceSessionID)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testCoordinatorFailureDoesNotDeleteReplacementOfAdmittedSession() async throws {
        let source = FakeCaptureSource()
        let base = temporaryFolder()
        var original: URL?
        var replacement: URL?
        let engine = RecordingEngine(
            captureSource: source,
            coordinatorFactory: { outputs, _, _, _, _ in
                let moved = base.appendingPathComponent("original", isDirectory: true)
                try FileManager.default.moveItem(at: outputs.folder, to: moved)
                try Data("original".utf8).write(to: moved.appendingPathComponent("original.txt"))
                try FileManager.default.createDirectory(at: outputs.folder, withIntermediateDirectories: false)
                try Data("replacement".utf8).write(to: outputs.folder.appendingPathComponent("sentinel"))
                original = moved
                replacement = outputs.folder
                throw TestError.failed
            },
            mixerBlockFrames: 4
        )

        do {
            _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: base)
            XCTFail("Expected coordinator failure")
        } catch {}

        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(original).appendingPathComponent("original.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(replacement).appendingPathComponent("sentinel").path))
        XCTAssertFalse(engine.isRecording)
        XCTAssertFalse(engine.isMonitoring)
    }

    func testStopMetadataDoesNotWriteReplacementSession() async throws {
        let source = FakeCaptureSource()
        let coordinator = FakeMediaCoordinator()
        let engine = RecordingEngine(captureSource: source, coordinatorFactory: { _, _, _, _, _ in coordinator }, mixerBlockFrames: 4)
        let base = temporaryFolder()
        let folder = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: base)
        let moved = base.appendingPathComponent("original", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let metadataURL = folder.appendingPathComponent(RecordingSessionMetadataStore.fileName)
        let replacement = Data("replacement".utf8)
        try replacement.write(to: metadataURL)
        try Data("keep".utf8).write(to: folder.appendingPathComponent("sentinel"))

        let result = await engine.stop()

        XCTAssertEqual(try Data(contentsOf: metadataURL), replacement)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("sentinel").path))
        XCTAssertEqual(result?.health.metadataWriteFailures, 1)
    }
    func testRecordingMetadataPersistsIntervalsAndWindowIdentity() async throws {
        let source = FakeCaptureSource()
        let coordinator = FakeMediaCoordinator()
        let interval = RecordedScreenInterval(startSeconds: 1, endSeconds: 2)
        let window = RecordedTeamsWindowIdentity(processID: 7, windowID: 9, title: "Teams call")
        coordinator.outcome = RecordingMediaOutcome(
            finalURL: URL(fileURLWithPath: "/tmp/recording.mp4"), mediaKind: .video,
            screenIntervals: [interval], capturedWindow: window, recoveryState: .none,
            videoDroppedFrames: 2, videoFailureDescription: nil, safetyCleanupDiagnostic: nil
        )
        var written: RecordingSessionMetadata?
        let engine = RecordingEngine(
            captureSource: source,
            coordinatorFactory: { _, _, _, _, _ in coordinator },
            metadataWriter: { metadata, _ in written = metadata },
            mixerBlockFrames: 4
        )
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        let result = await engine.stop()

        XCTAssertEqual(written?.mediaKind, .video)
        XCTAssertEqual(written?.screenIntervals, [interval])
        XCTAssertEqual(written?.capturedTeamsWindow, window)
        XCTAssertEqual(result?.health.videoDroppedFrames, 2)
    }

    func testMetadataFailurePreservesFinalRecordingResult() async throws {
        let source = FakeCaptureSource()
        let coordinator = FakeMediaCoordinator()
        let finalURL = URL(fileURLWithPath: "/tmp/final.mp4")
        coordinator.outcome = RecordingMediaOutcome(finalURL: finalURL, mediaKind: .video, screenIntervals: [], capturedWindow: nil, recoveryState: .none, videoDroppedFrames: 0, videoFailureDescription: nil, safetyCleanupDiagnostic: nil)
        let engine = RecordingEngine(captureSource: source, coordinatorFactory: { _, _, _, _, _ in coordinator }, metadataWriter: { _, _ in throw TestError.failed }, mixerBlockFrames: 4)
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: nil, baseFolder: temporaryFolder())
        let result = await engine.stop()

        XCTAssertEqual(result?.recordingURL, finalURL)
        XCTAssertEqual(result?.health.metadataWriteFailures, 1)
        XCTAssertNotNil(result?.warning)
    }
    func testScreenFailureDoesNotDisconnectSystemAudio() async throws {
        let source = FakeCaptureSource()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in FakeWriter() },
            mixerBlockFrames: 4
        )
        try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: nil)

        source.emit(event: .screenCaptureFailed)
        await settle()

        XCTAssertTrue(engine.isMonitoring)
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertEqual(engine.captureStatus, .warning("Screen frame capture unavailable"))
    }

    func testMonitoringPublishesOnlyMicrophoneBeforeRecordingStarts() async throws {
        let source = FakeCaptureSource()
        let publisher = FakeVirtualMicPublisher()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in FakeWriter() },
            mixerBlockFrames: 4,
            virtualMicPublisher: publisher
        )

        try await engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "AirPods-UID"
        )
        source.emit(try block(.system, frame: 0, samples: [0.9, 0.8]))
        source.emit(try block(.microphone, frame: 0, samples: [0.3, -0.2]))
        await settle()

        XCTAssertFalse(engine.isRecording)
        XCTAssertEqual(publisher.startCount, 1)
        XCTAssertEqual(engine.virtualMicPublisherState, .ready)
        XCTAssertEqual(publisher.publishedLeft, [[0.3, -0.2]])
        XCTAssertEqual(publisher.publishedRight, [[0.3, -0.2]])

        await engine.stopMonitoring()
        XCTAssertEqual(publisher.stopCount, 1)
        XCTAssertEqual(engine.virtualMicPublisherState, .stopped)
    }

    func testPublisherWriteFailureBecomesObservableDuringMonitoring() async throws {
        let source = FakeCaptureSource()
        let publisher = FakeVirtualMicPublisher()
        publisher.becomeUnavailableOnPublish = true
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in FakeWriter() },
            mixerBlockFrames: 4,
            virtualMicPublisher: publisher
        )

        try await engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "AirPods-UID"
        )
        source.emit(try block(.microphone, frame: 0, samples: [0.3, -0.2]))
        await settle()

        XCTAssertEqual(engine.virtualMicPublisherState, .unavailable)
    }

    func testPendingMuteStateUpdateCannotOverwriteStoppedPublisherState() async throws {
        let source = FakeCaptureSource()
        let publisher = FakeVirtualMicPublisher()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in FakeWriter() },
            mixerBlockFrames: 4,
            virtualMicPublisher: publisher
        )
        try await engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "AirPods-UID"
        )

        engine.applyInputMuteToAudioPaths(true)
        await engine.stopMonitoring()
        await settle()

        XCTAssertEqual(engine.virtualMicPublisherState, .stopped)
    }

    func testSilenceReminderReadsRawConnectedPCMAndImmediateMuteGate() async throws {
        let (engine, _, source) = coordinatorEngine()
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await engine.start(selection: .allSystemAudio, microphoneUID: "A", baseFolder: root)
        let system = try block(.system, frame: 0, samples: [0, 0, 0, 0])
        let mic = try block(.microphone, frame: 0, samples: [0, 0, 0, 0])
        source.emit(system)
        source.emit(mic)
        XCTAssertNil(engine.silenceEpisode(at: RecordingSilenceClock.now))
        engine.setSilenceObservationEnabled(true)
        source.emit(system)
        XCTAssertNil(engine.silenceEpisode(at: RecordingSilenceClock.now))
        source.emit(mic)
        let old = try XCTUnwrap(engine.silenceEpisode(at: RecordingSilenceClock.now))
        engine.applyInputMuteToAudioPaths(true)
        XCTAssertNil(engine.silenceEpisode(at: RecordingSilenceClock.now))
        source.emit(system)
        source.emit(mic)
        engine.applyInputMuteToAudioPaths(false)
        XCTAssertNil(engine.silenceEpisode(at: RecordingSilenceClock.now))
        source.emit(system)
        source.emit(mic)
        XCTAssertNotEqual(engine.silenceEpisode(at: RecordingSilenceClock.now), old)
        source.emit(event: .applicationDisconnected("Teams"))
        await settle()
        XCTAssertNil(engine.silenceEpisode(at: RecordingSilenceClock.now))
        _ = await engine.stop()
        XCTAssertNil(engine.silenceEpisode(at: RecordingSilenceClock.now))
    }

    func testImmediateMuteGateSilencesRecordingBeforeDisplayNotification() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let publisher = FakeVirtualMicPublisher()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in writer },
            mixerBlockFrames: 4,
            virtualMicPublisher: publisher
        )
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: "AirPods-UID",
            baseFolder: temporaryFolder()
        )

        engine.applyInputMuteToAudioPaths(true)
        XCTAssertFalse(engine.micMuted)
        XCTAssertEqual(publisher.muteCalls, [true])

        source.emit(try block(.system, frame: 0, samples: [0, 0, 0, 0]))
        source.emit(try block(.microphone, frame: 0, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertEqual(writer.blocks.count, 1)
        XCTAssertTrue(writer.blocks[0].left.allSatisfy { $0 == 0 })
        XCTAssertTrue(writer.blocks[0].right.allSatisfy { $0 == 0 })

        engine.updateMicMuteDisplay(true)
        XCTAssertTrue(engine.micMuted)
        _ = await engine.stop()
    }

    func testStartDoesNotRequireBlackHoleDevice() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)

        let folder = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: "BuiltInMicrophone",
            baseFolder: temporaryFolder()
        )

        XCTAssertEqual(source.startedSelection, .allSystemAudio)
        XCTAssertEqual(source.startedMicrophoneUID, "BuiltInMicrophone")
        XCTAssertTrue(engine.isRecording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testSelectedAppDisconnectKeepsRecordingActive() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        source.emit(event: .applicationDisconnected("Teams"))
        await settle()
        source.emit(try block(.microphone, frame: 0, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertTrue(engine.isRecording)
        XCTAssertFalse(engine.isSystemCaptureConnected)
        XCTAssertEqual(writer.blocks.count, 1)
        XCTAssertEqual(try XCTUnwrap(writer.blocks.first?.left.first), 0.48, accuracy: 0.001)
    }

    func testTeamsMixedSignalWatchdogHandlesZerosWithoutRestartingRecording() async throws {
        let (engine, media, source) = coordinatorEngine()
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await engine.start(selection: .application(app), microphoneUID: "A", baseFolder: root)
        let before = engine.continuitySnapshot
        let start = engine.silenceClock()
        XCTAssertNil(engine.checkTeamsAudio(at: start + 9))
        XCTAssertEqual(engine.checkTeamsAudio(at: start + 16)?.code, .systemAudioSilent)
        XCTAssertTrue(source.refreshes.isEmpty, "Do not reconfigure before the first real signal")
        func emit(_ offset: Int64, _ remote: Float) throws {
            let right = [Float](repeating: remote, count: 4)
            try source.emit(.stereo(source: .system, startFrame: offset, left: [0,0,0,0], right: right))
            source.emit(try block(.microphone, frame: offset, samples: [0.1,0.1,0.1,0.1]))
        }
        try emit(0, 0.25)
        try emit(4, 0)
        await waitUntil { media.audioBlocks.count == 2 }
        await settle()
        let now = engine.silenceClock()
        XCTAssertNil(engine.checkTeamsAudio(at: now + 9))
        XCTAssertEqual(engine.checkTeamsAudio(at: now + 11)?.code, .systemAudioSilent)
        XCTAssertTrue(source.refreshes.isEmpty)
        _ = engine.checkTeamsAudio(at: now + 16)
        await waitUntil { source.refreshes == [app] }
        _ = engine.checkTeamsAudio(at: now + 600)
        await settle()
        XCTAssertEqual(source.refreshes, [app])
        XCTAssertEqual(engine.continuitySnapshot, before)
        XCTAssertEqual(source.stopCount, 0)
        try emit(8, 0.25)
        await settle()
        XCTAssertNil(engine.checkTeamsAudio(at: engine.silenceClock()))
        XCTAssertGreaterThan(try XCTUnwrap(media.audioBlocks.last?.right.first), 0.1)
        source.emit(event: .applicationDisconnected("Teams"))
        await waitUntil { !engine.isSystemCaptureConnected }
        XCTAssertEqual(engine.checkTeamsAudio(at: now + 700)?.code, .systemAudioDisconnected)
        XCTAssertEqual(source.refreshes, [app])
        _ = await engine.stop()
        XCTAssertNil(engine.checkTeamsAudio(at: now + 800))
    }

    func testTeamsWatchdogRetriesSkippedCheckButNotSubmittedFilter() async throws {
        let (engine, media, source) = coordinatorEngine()
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await engine.start(selection: .application(app), microphoneUID: "A", baseFolder: root)
        for kind in [AudioSourceKind.system, .microphone] {
            source.emit(try block(kind, frame: 0, samples: [0.25,0,0,0]))
        }
        await waitUntil { media.audioBlocks.count == 1 }
        await settle()
        let now = engine.silenceClock()
        source.skipRefresh = true
        _ = engine.checkTeamsAudio(at: now + 16)
        await waitUntil { source.refreshes.count == 1 }
        source.skipRefresh = false
        _ = engine.checkTeamsAudio(at: now + 19)
        await settle()
        XCTAssertEqual(source.refreshes.count, 1)
        _ = engine.checkTeamsAudio(at: now + 22)
        await waitUntil { source.refreshes.count == 2 }
        _ = engine.checkTeamsAudio(at: now + 190)
        await settle()
        XCTAssertEqual(source.refreshes.count, 2)
        _ = await engine.stop()
    }

    func testTeamsAudioRecoveryAndStopInvalidateLateFilterResults() async throws {
        let (engine, media, source) = coordinatorEngine()
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await engine.start(selection: .application(app), microphoneUID: "A", baseFolder: root)
        source.pauseRefresh = true
        func signal(_ frame: Int64) async throws {
            for kind in [AudioSourceKind.system, .microphone] {
                source.emit(try block(kind, frame: frame, samples: [0.25,0,0,0]))
            }
            await waitUntil { media.audioBlocks.last?.startFrame == frame }
            await settle()
        }
        try await signal(0)
        let now = engine.silenceClock()
        _ = engine.checkTeamsAudio(at: now + 16)
        await waitUntil { source.pendingRefresh != nil }
        try await signal(4)
        source.pendingRefresh?.resume()
        source.pendingRefresh = nil
        await waitUntil { source.cancelledRefreshes == 1 }
        _ = engine.checkTeamsAudio(at: now + 60)
        await settle()
        XCTAssertEqual(source.refreshes.count, 1)
        _ = engine.checkTeamsAudio(at: now + 140)
        await waitUntil { source.pendingRefresh != nil }
        _ = await engine.stop()
        source.pendingRefresh?.resume()
        source.pendingRefresh = nil
        await waitUntil { source.cancelledRefreshes == 2 }
        XCTAssertFalse(engine.isRecording)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 1)
    }

    func testAudioWatchdogLeavesAllSystemAndOtherAppsAlone() async throws {
        for selection in [ResolvedCaptureSelection.allSystemAudio,
                          .application(.init(processID: 42, bundleIdentifier: "org.example", name: "Other"))] {
            let (engine, _, source) = coordinatorEngine()
            let root = temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            _ = try await engine.start(selection: selection, microphoneUID: "A", baseFolder: root)
            XCTAssertNil(engine.checkTeamsAudio(at: engine.silenceClock() + 60))
            XCTAssertTrue(source.refreshes.isEmpty)
            _ = await engine.stop()
        }
    }

    func testReconnectUpdatesActiveSourceWithoutRecreatingWriterOrMicrophone() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        let original = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        let restarted = CaptureApplication(
            processID: 99,
            bundleIdentifier: original.bundleIdentifier,
            name: original.name
        )
        let folder = try await engine.start(
            selection: .application(original),
            microphoneUID: "BuiltInMicrophone",
            baseFolder: temporaryFolder()
        )
        source.emit(event: .applicationDisconnected(original.name))
        await settle()

        try await engine.reconnect(selection: .application(restarted))

        XCTAssertEqual(source.reconnectedSelection, .application(restarted))
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertTrue(engine.isRecording)
        XCTAssertTrue(engine.isMonitoring)
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        XCTAssertEqual(engine.outputFolder, folder)
        XCTAssertEqual(writer.closeCount, 0)
    }

    func testReconnectPreservesCompleteRecordingContinuityContract() async throws {
        let source = FakeCaptureSource()
        let factory = FakeWriterFactory()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: factory.makeWriter,
            mixerBlockFrames: 4
        )
        let original = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        let restarted = CaptureApplication(
            processID: 99,
            bundleIdentifier: original.bundleIdentifier,
            name: original.name
        )
        let baseFolder = temporaryFolder()
        let folder = try await engine.start(
            selection: .application(original),
            microphoneUID: "AirPods-UID",
            baseFolder: baseFolder
        )
        engine.toggleMicMute()
        source.emit(event: .applicationDisconnected(original.name))
        await settle()
        let before = engine.continuitySnapshot

        try await engine.reconnect(selection: .application(restarted))
        let after = engine.continuitySnapshot
        source.emit(try block(.microphone, frame: 0, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertEqual(factory.createCount, 1)
        XCTAssertEqual(factory.requestedURLs, [folder.appendingPathComponent("recording.m4a")])
        XCTAssertEqual(before, after)
        XCTAssertEqual(source.streamIdentityAtStart, source.streamIdentityAtReconnect)
        XCTAssertEqual(source.filterUpdateCount, 1)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertTrue(engine.isRecording)
        XCTAssertTrue(engine.micMuted)
        XCTAssertTrue(factory.writers[0].blocks.allSatisfy { $0.left.allSatisfy { $0 == 0 } })
    }

    func testReconnectRejectsCrossBundleTarget() async throws {
        let source = FakeCaptureSource()
        let engine = makeEngine(source: source, writer: FakeWriter())
        let original = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        let other = CaptureApplication(
            processID: 99,
            bundleIdentifier: "com.apple.Music",
            name: "Music"
        )
        _ = try await engine.start(
            selection: .application(original),
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(event: .applicationDisconnected(original.name))
        await settle()

        await XCTAssertThrowsErrorAsync(
            try await engine.reconnect(selection: .application(other))
        )

        XCTAssertEqual(source.reconnectCount, 0)
        XCTAssertFalse(engine.isSystemCaptureConnected)
    }

    func testReconnectRequiresDisconnectedSelectedApplicationSession() async throws {
        let source = FakeCaptureSource()
        let engine = makeEngine(source: source, writer: FakeWriter())
        let application = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        _ = try await engine.start(
            selection: .application(application),
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        await XCTAssertThrowsErrorAsync(
            try await engine.reconnect(selection: .application(application))
        )

        XCTAssertEqual(source.reconnectCount, 0)
        XCTAssertTrue(engine.isSystemCaptureConnected)
    }

    func testFailedReconnectKeepsRecordingMicrophoneAndDisconnectedSystemAudio() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        let application = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        _ = try await engine.start(
            selection: .application(application),
            microphoneUID: "BuiltInMicrophone",
            baseFolder: temporaryFolder()
        )
        source.emit(event: .applicationDisconnected(application.name))
        await settle()
        source.reconnectError = CaptureSourceError.selectedApplicationUnavailable

        do {
            try await engine.reconnect(selection: .application(application))
            XCTFail("Expected reconnect failure")
        } catch {
            XCTAssertEqual(error as? CaptureSourceError, .selectedApplicationUnavailable)
        }
        source.emit(try block(.microphone, frame: 0, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertTrue(engine.isRecording)
        XCTAssertTrue(engine.isMonitoring)
        XCTAssertFalse(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.stopCount, 0)
        XCTAssertEqual(writer.closeCount, 0)
        XCTAssertEqual(writer.blocks.count, 1)
    }

    func testConcurrentReconnectRequestsCoalesceToOneSourceOperation() async throws {
        let source = FakeCaptureSource()
        source.pauseReconnect = true
        let engine = makeEngine(source: source, writer: FakeWriter())
        let application = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        _ = try await engine.start(
            selection: .application(application),
            microphoneUID: "BuiltInMicrophone",
            baseFolder: temporaryFolder()
        )
        source.emit(event: .applicationDisconnected(application.name))
        await waitUntil { !engine.isSystemCaptureConnected }

        let first = Task { @MainActor in try await engine.reconnect(selection: .application(application)) }
        await waitUntil { source.reconnectCount == 1 }
        let secondEntered = expectation(description: "Second caller enters the main-actor reconnect")
        let second = Task { @MainActor in
            secondEntered.fulfill()
            try await engine.reconnect(selection: .application(application))
        }
        await fulfillment(of: [secondEntered], timeout: 2)

        XCTAssertEqual(source.reconnectCount, 1)
        source.resumeAllReconnects()
        try await first.value
        try await second.value
        XCTAssertEqual(source.reconnectCount, 1)
    }

    func testDifferentReconnectTargetsDoNotCoalesce() async throws {
        let source = FakeCaptureSource()
        source.pauseReconnect = true
        let engine = makeEngine(source: source, writer: FakeWriter())
        let original = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        let firstTarget = CaptureApplication(
            processID: 99,
            bundleIdentifier: original.bundleIdentifier,
            name: original.name
        )
        let secondTarget = CaptureApplication(
            processID: 100,
            bundleIdentifier: original.bundleIdentifier,
            name: original.name
        )
        _ = try await engine.start(
            selection: .application(original),
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(event: .applicationDisconnected(original.name))
        await settle()

        let first = Task { @MainActor in
            try await engine.reconnect(selection: .application(firstTarget))
        }
        await waitUntil { source.reconnectCount == 1 }
        await XCTAssertThrowsErrorAsync(
            try await engine.reconnect(selection: .application(secondTarget))
        )

        XCTAssertEqual(source.reconnectCount, 1)
        source.resumeReconnect()
        try await first.value
    }

    func testStopWinsOverLateSuccessfulReconnect() async throws {
        let source = FakeCaptureSource()
        source.pauseReconnect = true
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        let application = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        _ = try await engine.start(
            selection: .application(application),
            microphoneUID: "BuiltInMicrophone",
            baseFolder: temporaryFolder()
        )
        source.emit(event: .applicationDisconnected(application.name))
        await settle()

        let reconnect = Task { @MainActor in
            try await engine.reconnect(selection: .application(application))
        }
        await waitUntil { source.reconnectCount == 1 }
        let stop = Task { @MainActor in await engine.stop() }
        await waitUntil { source.stopCount == 1 }
        source.resumeReconnect()
        _ = await stop.value

        do {
            try await reconnect.value
            XCTFail("Stopped recording must reject a late reconnect completion")
        } catch {
            XCTAssertEqual(error as? CaptureSourceError, .streamStartCancelled)
        }
        XCTAssertFalse(engine.isRecording)
        XCTAssertFalse(engine.isMonitoring)
        XCTAssertEqual(writer.closeCount, 1)
    }

    func testMicrophoneDisconnectKeepsSystemRecordingActive() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        source.emit(event: .microphoneDisconnected)
        await settle()
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertTrue(engine.isRecording)
        XCTAssertFalse(engine.isMicrophoneCaptureConnected)
        XCTAssertEqual(writer.blocks.count, 1)
        XCTAssertEqual(try XCTUnwrap(writer.blocks.first?.left.first), 0.48, accuracy: 0.001)
    }

    func testStopFlushesMixerAndClosesWriterOnce() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(try block(.system, frame: 0, samples: [0.5, 0.5, 0.5, 0.5]))
        source.emit(try block(.microphone, frame: 0, samples: [0.5, 0.5, 0.5, 0.5]))

        let result = await engine.stop()
        let second = await engine.stop()

        XCTAssertNotNil(result)
        XCTAssertNil(second)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertEqual(writer.closeCount, 1)
        XCTAssertEqual(writer.blocks.count, 1)
        XCTAssertEqual(writer.events, ["write", "close"])
    }

    func testConversionFailureAppearsInHealthReport() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        source.emit(event: .conversionFailed(.system))
        let result = await engine.stop()

        XCTAssertEqual(result?.health.conversionFailures, 1)
        XCTAssertTrue(result?.health.summary.contains("conversion failures") == true)
    }

    func testTerminalCaptureFailureAppearsInCompletedHealthReport() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let completion = RecordingResultCapture()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in writer },
            mixerBlockFrames: 4,
            onRecordingStopped: { completion.store($0) }
        )
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        source.emit(event: .streamFailed)
        await waitUntil { completion.value != nil }

        XCTAssertEqual(completion.value?.health.streamFailures, 1)
        XCTAssertFalse(engine.isRecording)
    }

    func testTimelineDiscontinuityIsReportedWithoutPaddingElapsedDuration() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [0, 0, 0, 0]))
        source.emit(try block(.system, frame: 48_000 * 3_600, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 48_000 * 3_600, samples: [0, 0, 0, 0]))
        await settle()
        let result = await engine.stop()

        XCTAssertEqual(writer.blocks.count, 2)
        XCTAssertEqual(writer.physicalFrameCount, 8)
        XCTAssertEqual(result?.health.timelineDiscontinuities, 1)
    }

    func testStopBoundsOneHourSparseSourceGap() async throws {
        let futureFrame: Int64 = 48_000 * 3_600
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [0, 0, 0, 0]))
        source.emit(try block(
            .system,
            frame: futureFrame,
            samples: Array(repeating: 1, count: 8)
        ))

        let result = await engine.stop()

        XCTAssertEqual(writer.blocks.map(\.startFrame), [0, futureFrame, futureFrame + 4])
        XCTAssertEqual(writer.physicalFrameCount, 12)
        XCTAssertEqual(result?.health.timelineDiscontinuities, 1)
    }

    func testStopWritesExactPartialTail() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1]))

        _ = await engine.stop()

        XCTAssertEqual(writer.blocks.map(\.left.count), [3])
        XCTAssertEqual(writer.physicalFrameCount, 3)
    }

    func testWriterOpenFailureRollsBackSourceAndEmptyFolder() async throws {
        let source = FakeCaptureSource()
        let attemptedURL = URLBox()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { url in
                attemptedURL.value = url
                throw FakeFailure.writerOpen
            },
            mixerBlockFrames: 4
        )
        let baseFolder = temporaryFolder()
        try FileManager.default.createDirectory(
            at: baseFolder,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: baseFolder) }

        do {
            _ = try await engine.start(
                selection: .allSystemAudio,
                microphoneUID: nil,
                baseFolder: baseFolder
            )
            XCTFail("Expected writer open failure")
        } catch {
            XCTAssertTrue(error is RecordingEngineError)
        }

        let attemptedFolder = try XCTUnwrap(attemptedURL.value?.deletingLastPathComponent())
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertFalse(engine.isMonitoring)
        XCTAssertFalse(engine.isRecording)
        let result = await engine.stop()
        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: attemptedFolder.path))
    }

    func testConcurrentSameMonitoringRequestCoalescesOneSourceStart() async throws {
        let source = FakeCaptureSource()
        source.pauseStarts = true
        let engine = makeEngine(source: source, writer: FakeWriter())

        async let first: Void = engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "mic-a"
        )
        await waitUntil { source.hasPausedStart }
        async let second: Void = engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "mic-a"
        )
        await settle()
        source.resumeAllStarts()
        try await first
        try await second

        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(source.maximumConcurrentStarts, 1)
        XCTAssertTrue(engine.isMonitoring)
    }

    func testDifferentMonitoringRequestWaitsThenRestarts() async throws {
        let source = FakeCaptureSource()
        source.pauseStarts = true
        let engine = makeEngine(source: source, writer: FakeWriter())
        let teams = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )

        async let first: Void = engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "mic-a"
        )
        await waitUntil { source.hasPausedStart }
        async let second: Void = engine.startMonitoring(
            selection: .application(teams),
            microphoneUID: "mic-b"
        )
        await settle()
        source.resumeNextStart()
        await waitUntil { source.hasPausedStart }
        source.resumeNextStart()
        try await first
        try await second

        XCTAssertEqual(source.startedSelections, [.allSystemAudio, .application(teams)])
        XCTAssertEqual(source.maximumConcurrentStarts, 1)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertTrue(engine.isMonitoring)
    }

    func testFailedMonitoringRequestCannotPolluteNewSession() async throws {
        let source = FakeCaptureSource()
        source.pauseStarts = true
        source.startErrors[1] = CaptureSourceError.streamFailure
        let engine = makeEngine(source: source, writer: FakeWriter())
        let teams = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )

        async let first: Void = engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "mic-a"
        )
        await waitUntil { source.hasPausedStart }
        async let second: Void = engine.startMonitoring(
            selection: .application(teams),
            microphoneUID: "mic-b"
        )
        source.resumeNextStart()
        await waitUntil { source.hasPausedStart }
        source.resumeNextStart()

        do {
            try await first
            XCTFail("Expected first monitoring request to fail")
        } catch {}
        try await second

        XCTAssertTrue(engine.isMonitoring)
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        XCTAssertNil(engine.captureStatus)
    }

    func testConcurrentRecordingStartsCreateOneWriter() async throws {
        let source = FakeCaptureSource()
        source.pauseStarts = true
        let factory = FakeWriterFactory()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: factory.makeWriter,
            mixerBlockFrames: 4
        )
        let baseFolder = temporaryFolder()

        async let first = engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: baseFolder
        )
        await waitUntil { source.hasPausedStart }
        async let second = engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: baseFolder
        )
        await settle()
        source.resumeAllStarts()
        let folders = try await [first, second]

        XCTAssertEqual(factory.createCount, 1)
        XCTAssertEqual(Set(folders).count, 1)
        _ = await engine.stop()
    }

    func testTerminalEventDuringRecordingFinalizesOnce() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [0, 0, 0, 0]))
        source.emit(event: .streamStoppedBySystem)
        await settle()

        await waitUntil { !engine.isRecording }
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertTrue(engine.isSystemCaptureConnected)
        XCTAssertTrue(engine.isMicrophoneCaptureConnected)
        XCTAssertEqual(writer.closeCount, 1)
    }

    func testMonitorOnlyTerminalEventAllowsSameSelectionRestart() async throws {
        let source = FakeCaptureSource()
        let engine = makeEngine(source: source, writer: FakeWriter())
        try await engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: nil
        )

        source.emit(event: .streamFailed)
        await settle()
        XCTAssertFalse(engine.isMonitoring)

        try await engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: nil
        )

        XCTAssertEqual(source.startCount, 2)
        XCTAssertTrue(engine.isMonitoring)
    }

    func testConnectionSnapshotCarriesSourceIdentityAndClearsAfterStop() async throws {
        let source = FakeCaptureSource()
        let engine = makeEngine(source: source, writer: FakeWriter())
        let application = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        let selection = ResolvedCaptureSelection.application(application)

        try await engine.startMonitoring(
            selection: selection,
            microphoneUID: "BuiltInMicrophone"
        )
        let activeSnapshot = engine.captureConnectionSnapshot
        let sourceSessionID = try XCTUnwrap(activeSnapshot.sourceSessionID)

        XCTAssertEqual(activeSnapshot.activeSelection, selection)
        XCTAssertTrue(activeSnapshot.isMonitoring)
        XCTAssertTrue(activeSnapshot.isSystemCaptureConnected)

        source.emit(event: .applicationDisconnected(application.name))
        await settle()

        XCTAssertEqual(
            engine.captureConnectionSnapshot,
            CaptureConnectionSnapshot(
                sourceSessionID: sourceSessionID,
                activeSelection: selection,
                isMonitoring: true,
                isSystemCaptureConnected: false
            )
        )

        await engine.stopMonitoring()

        XCTAssertEqual(engine.captureConnectionSnapshot, .idle)
    }

    func testNoAudioStopDoesNotWritePhantomBlock() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        _ = await engine.stop()

        XCTAssertTrue(writer.blocks.isEmpty)
        XCTAssertEqual(writer.closeCount, 1)
    }

    func testConcurrentStopsCloseWriterOnlyOnce() async throws {
        let source = FakeCaptureSource()
        source.pauseStop = true
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        async let first = engine.stop()
        await waitUntil { source.stopCount == 1 }
        async let second = engine.stop()
        let secondResult = await second
        source.resumeStop()
        let firstResult = await first
        let results = [firstResult, secondResult]

        XCTAssertEqual(results.compactMap { $0 }.count, 1)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertEqual(writer.closeCount, 1)
    }

    func testCallbackBarrierFlushesAcceptedFrameAndDropsOldSession() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )

        source.emit(try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        source.emit(try block(.microphone, frame: 0, samples: [0, 0, 0, 0]))
        let result = await engine.stop()
        source.emit(try block(.system, frame: 4, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertNotNil(result)
        XCTAssertEqual(writer.blocks.count, 1)
        XCTAssertEqual(writer.closeCount, 1)
    }

    func testOldSessionCallbackCannotWriteToNewSessionWriter() async throws {
        let source = FakeCaptureSource()
        let writer = FakeWriter()
        let engine = makeEngine(source: source, writer: writer)
        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        _ = await engine.stop()
        writer.resetBlocks()

        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: nil,
            baseFolder: temporaryFolder()
        )
        source.emitFromSession(0, try block(.system, frame: 0, samples: [1, 1, 1, 1]))
        await settle()

        XCTAssertTrue(writer.blocks.isEmpty)
        _ = await engine.stop()
    }

    private func createCaptionRuntime(in root: URL) throws -> URL {
        let runtime = root.appendingPathComponent("Live Speech 1")
        try FileManager.default.createDirectory(at: runtime.appendingPathComponent("python/bin"), withIntermediateDirectories: true)
        let model = root.appendingPathComponent("Qwen HK 1.7B v2.1")
        try FileManager.default.createDirectory(at: model.appendingPathComponent("bin"), withIntermediateDirectories: true)
        for name in ["bin/llama-server", "Qwen3-ASR-1.7B-Cantonese-HK-Q8_0.gguf", "Qwen3-ASR-1.7B-Cantonese-HK.mmproj-Q8_0.gguf"] {
            try Data().write(to: model.appendingPathComponent(name))
        }
        return runtime
    }

    private func temporaryFolder() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func makeEngine(source: FakeCaptureSource, writer: FakeWriter) -> RecordingEngine {
        RecordingEngine(
            captureSource: source,
            writerFactory: { _ in writer },
            mixerBlockFrames: 4
        )
    }

    private func coordinatorEngine() -> (RecordingEngine, FakeMediaCoordinator, FakeCaptureSource) {
        let source = FakeCaptureSource()
        let coordinator = FakeMediaCoordinator()
        let engine = RecordingEngine(captureSource: source, coordinatorFactory: { outputs, sessionID, epoch, revision, pixelFormat in
            coordinator.configure(outputs: outputs, sourceSessionID: sessionID, epoch: epoch, revision: revision, pixelFormat: pixelFormat)
            return coordinator
        }, mixerBlockFrames: 4)
        return (engine, coordinator, source)
    }

    private func teamsWindow(id: UInt32) -> TeamsWindowSnapshot {
        TeamsWindowSnapshot(
            identity: TeamsWindowIdentity(processID: teamsProcessID, windowID: id),
            title: "Teams meeting \(id)",
            frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            isOnScreen: true,
            layer: 0
        )
    }

    private var teamsProcessID: pid_t { 3016 }

    private func assertScreenState(
        _ state: MeetingScreenCaptureState,
        identity: TeamsWindowIdentity,
        capturing: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch state {
        case let .capturing(descriptor) where capturing:
            XCTAssertEqual(descriptor.identity, identity, file: file, line: line)
        case let .waiting(descriptors) where !capturing:
            XCTAssertEqual(descriptors.map(\.identity), [identity], file: file, line: line)
        default:
            XCTFail("Unexpected screen state: \(state)", file: file, line: line)
        }
    }

    private func assertFrameUnavailable(
        _ state: MeetingScreenCaptureState,
        identity: TeamsWindowIdentity,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .frameUnavailable(descriptor) = state else {
            return XCTFail("Unexpected screen state: \(state)", file: file, line: line)
        }
        XCTAssertEqual(descriptor.identity, identity, file: file, line: line)
    }

    private func assertAwaitingFrames(
        _ state: MeetingScreenCaptureState,
        identity: TeamsWindowIdentity,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .awaitingFrames(descriptor) = state else {
            return XCTFail("Unexpected screen state: \(state)", file: file, line: line)
        }
        XCTAssertEqual(descriptor.identity, identity, file: file, line: line)
    }

    private func assertTargetLost(
        _ state: MeetingScreenCaptureState,
        identity: TeamsWindowIdentity,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .targetLost(descriptor) = state else {
            return XCTFail("Unexpected screen state: \(state)", file: file, line: line)
        }
        XCTAssertEqual(descriptor?.identity, identity, file: file, line: line)
    }

    private func videoFrame(seconds: Int64, valid: Bool = true) throws -> ScreenVideoFrame {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(
            nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer
        ), kCVReturnSuccess)
        return ScreenVideoFrame(
            pixelBuffer: try XCTUnwrap(buffer),
            sourcePTS: valid ? CMTime(value: seconds, timescale: 1) : .invalid,
            status: .complete,
            filterRevision: CaptureFilterRevision(sessionGeneration: 1, revision: 1)
        )
    }

    private func block(_ source: AudioSourceKind, frame: Int64, samples: [Float]) throws -> AudioFrameBlock {
        try AudioFrameBlock.stereo(source: source, startFrame: frame, left: samples, right: samples)
    }

    private func settle() async {
        await Task.yield()
        await Task.yield()
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Condition was not reached", file: file, line: line)
    }
}

private final class RecordingResultCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RecordingResult?

    var value: RecordingResult? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func store(_ value: RecordingResult?) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}

private final class FakeCaptureSource: CaptureSourceProtocol, @unchecked Sendable {
    @MainActor var refreshes: [CaptureApplication] = []
    @MainActor var skipRefresh = false
    @MainActor var pauseRefresh = false
    @MainActor var pendingRefresh: CheckedContinuation<Void, Never>?
    @MainActor var cancelledRefreshes = 0
    @MainActor func refreshTeamsAudio(_ application: CaptureApplication) async -> Bool {
        guard !Task.isCancelled else { return false }
        refreshes.append(application)
        if pauseRefresh {
            await withCheckedContinuation { pendingRefresh = $0 }
            if Task.isCancelled { cancelledRefreshes += 1 }
        }
        return !skipRefresh
    }
    let screenVideoFormat = ScreenVideoFormat(width: 1_600, height: 900, pixelFormat: kCVPixelFormatType_32BGRA)
    var supportsLiveMicrophoneSwitch = true
    private let streamIdentity = UUID()
    private let callbackLock = NSLock()
    private var onAudio: ((AudioFrameBlock) -> Void)?
    private var onEvent: ((CaptureEvent) -> Void)?
    private var onVideo: ((ScreenVideoFrame) -> Void)?
    private var audioHandlers: [(AudioFrameBlock) -> Void] = []
    private var videoHandlers: [(ScreenVideoFrame) -> Void] = []
    private(set) var startedSelection: ResolvedCaptureSelection?
    private(set) var startedMicrophoneUID: String?
    private(set) var stopCount = 0
    private(set) var startCount = 0
    private(set) var activeStarts = 0
    private(set) var maximumConcurrentStarts = 0
    private(set) var startedSelections: [ResolvedCaptureSelection] = []
    private(set) var reconnectedSelection: ResolvedCaptureSelection?
    @MainActor private(set) var reconnectCount = 0
    private(set) var filterUpdateCount = 0
    private(set) var videoTargets: [TeamsWindowIdentity?] = []
    private(set) var videoRevisions: [CaptureFilterRevision] = []
    private(set) var streamIdentityAtStart: UUID?
    private(set) var streamIdentityAtReconnect: UUID?
    var pauseStarts = false
    @MainActor var pauseReconnect = false
    var startErrors: [Int: Error] = [:]
    var reconnectError: Error?
    var pauseStop = false
    var pauseVideoTargetUpdates = false
    var pauseMicrophoneSwitch = false
    var microphoneSwitchOutcome: MicrophoneSwitchOutcome?
    private(set) var microphoneSwitchCount = 0
    private(set) var activeMicrophoneSwitches = 0
    private(set) var maximumConcurrentMicrophoneSwitches = 0
    var windows: [TeamsWindowSnapshot] = []
    var teamsWindowRefreshError: Error?
    var videoTargetErrors: [Int: Error] = [:]
    // Tests release this barrier from the main actor after the waiter has registered.
    @MainActor var hasPausedStart: Bool { !startContinuations.isEmpty }
    @MainActor private var startContinuations: [CheckedContinuation<Void, Never>] = []
    @MainActor private var reconnectContinuations: [CheckedContinuation<Void, Never>] = []
    private var stopContinuation: CheckedContinuation<Void, Never>?
    private var videoTargetContinuations: [CheckedContinuation<CaptureFilterRevision, Error>] = []
    private var microphoneSwitchContinuations: [CheckedContinuation<MicrophoneSwitchOutcome, Never>] = []

    func refreshContent() async throws -> [CaptureApplication] { [] }

    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] {
        if let teamsWindowRefreshError { throw teamsWindowRefreshError }
        return windows
    }

    func updateVideoTarget(_ target: TeamsWindowIdentity?) async throws -> CaptureFilterRevision {
        videoTargets.append(target)
        let revision = CaptureFilterRevision(sessionGeneration: 1, revision: UInt64(videoTargets.count))
        videoRevisions.append(revision)
        if pauseVideoTargetUpdates {
            return try await withCheckedThrowingContinuation { continuation in
                videoTargetContinuations.append(continuation)
            }
        }
        if let error = videoTargetErrors[videoTargets.count] { throw error }
        return revision
    }

    func switchMicrophone(
        to microphoneUID: String?,
        lifecycle: MicrophoneSwitchLifecycleToken
    ) async -> MicrophoneSwitchOutcome {
        microphoneSwitchCount += 1
        activeMicrophoneSwitches += 1
        maximumConcurrentMicrophoneSwitches = max(maximumConcurrentMicrophoneSwitches, activeMicrophoneSwitches)
        defer { activeMicrophoneSwitches -= 1 }
        if pauseMicrophoneSwitch {
            return await withCheckedContinuation { continuation in
                microphoneSwitchContinuations.append(continuation)
            }
        }
        return microphoneSwitchOutcome ?? .switched(
            previousUID: startedMicrophoneUID,
            currentUID: microphoneUID
        )
    }

    func completeNextMicrophoneSwitch(with outcome: MicrophoneSwitchOutcome) {
        guard !microphoneSwitchContinuations.isEmpty else { return }
        microphoneSwitchContinuations.removeFirst().resume(returning: outcome)
    }

    @MainActor
    func reconnect(selection: ResolvedCaptureSelection) async throws {
        if pauseReconnect {
            await withCheckedContinuation { continuation in
                reconnectContinuations.append(continuation)
                reconnectCount += 1
            }
        } else {
            reconnectCount += 1
        }
        if let reconnectError { throw reconnectError }
        filterUpdateCount += 1
        streamIdentityAtReconnect = streamIdentity
        reconnectedSelection = selection
    }

    @MainActor func start(
        selection: ResolvedCaptureSelection,
        microphoneUID: String?,
        onAudio: @escaping (AudioFrameBlock) -> Void,
        onVideo: @escaping (ScreenVideoFrame) -> Void,
        onEvent: @escaping (CaptureEvent) -> Void
    ) async throws {
        startCount += 1
        let thisStart = startCount
        activeStarts += 1
        maximumConcurrentStarts = max(maximumConcurrentStarts, activeStarts)
        startedSelections.append(selection)
        defer { activeStarts -= 1 }
        if pauseStarts {
            await withCheckedContinuation { continuation in
                startContinuations.append(continuation)
            }
        }
        if let error = startErrors[thisStart] {
            throw error
        }
        startedSelection = selection
        startedMicrophoneUID = microphoneUID
        streamIdentityAtStart = streamIdentity
        storeHandlers(audio: onAudio, video: onVideo, event: onEvent)
    }

    func stop() async {
        stopCount += 1
        guard pauseStop else { return }
        await withCheckedContinuation { continuation in
            stopContinuation = continuation
        }
    }

    func emit(_ block: AudioFrameBlock) {
        callbackLock.lock()
        let handler = onAudio
        callbackLock.unlock()
        handler?(block)
    }

    func emit(event: CaptureEvent) {
        callbackLock.lock()
        let handler = onEvent
        callbackLock.unlock()
        handler?(event)
    }

    func emit(video: ScreenVideoFrame) {
        callbackLock.lock()
        let handler = onVideo
        callbackLock.unlock()
        handler?(video)
    }

    func emitVideoOnBackground(_ frame: ScreenVideoFrame) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                emit(video: frame)
                continuation.resume()
            }
        }
    }

    func emitOldVideo(_ index: Int, frame: ScreenVideoFrame) {
        callbackLock.lock()
        let handler = videoHandlers[index]
        callbackLock.unlock()
        handler(frame)
    }

    func emitFromSession(_ index: Int, _ block: AudioFrameBlock) {
        callbackLock.lock()
        let handler = audioHandlers[index]
        callbackLock.unlock()
        handler(block)
    }

    func resumeStop() {
        let continuation = stopContinuation
        stopContinuation = nil
        continuation?.resume()
    }

    @MainActor func resumeNextStart() {
        guard !startContinuations.isEmpty else { return }
        startContinuations.removeFirst().resume()
    }

    @MainActor func resumeAllStarts() {
        pauseStarts = false
        let continuations = startContinuations
        startContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    @MainActor func resumeReconnect() {
        guard !reconnectContinuations.isEmpty else { return }
        reconnectContinuations.removeFirst().resume()
    }

    @MainActor func resumeAllReconnects() {
        pauseReconnect = false
        let continuations = reconnectContinuations
        reconnectContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    func completeNextVideoTarget() {
        guard !videoTargetContinuations.isEmpty else { return }
        let continuation = videoTargetContinuations.removeFirst()
        let revision = videoRevisions[videoRevisions.count - videoTargetContinuations.count - 1]
        continuation.resume(returning: revision)
    }

    func failNextVideoTarget(_ error: Error) {
        guard !videoTargetContinuations.isEmpty else { return }
        videoTargetContinuations.removeFirst().resume(throwing: error)
    }

    private func storeHandlers(
        audio: @escaping (AudioFrameBlock) -> Void,
        video: @escaping (ScreenVideoFrame) -> Void,
        event: @escaping (CaptureEvent) -> Void
    ) {
        callbackLock.lock()
        onAudio = audio
        onVideo = video
        onEvent = event
        audioHandlers.append(audio)
        videoHandlers.append(video)
        callbackLock.unlock()
    }
}

private final class FakeWriter: MixedAudioWriting {
    private(set) var blocks: [MixedAudioBlock] = []
    private(set) var closeCount = 0
    private(set) var events: [String] = []

    var physicalFrameCount: Int {
        blocks.reduce(0) { $0 + $1.left.count }
    }

    func write(_ block: MixedAudioBlock) throws {
        blocks.append(block)
        events.append("write")
    }

    func close() throws {
        closeCount += 1
        events.append("close")
    }

    func resetBlocks() {
        blocks.removeAll()
    }
}

private enum TestError: Error { case failed }

private final class FakeMediaCoordinator: RecordingMediaCoordinating, @unchecked Sendable {
    private let lock = NSLock()
    private let videoEnqueueStarted = DispatchSemaphore(value: 0)
    private var blockedVideoEnqueue: DispatchSemaphore?
    var blockVideoEnqueue = false
    var outputs: RecordingOutputURLs?
    private(set) var sourceSessionID: UUID?
    private(set) var epoch: UInt64?
    private(set) var revision: CaptureFilterRevision?
    private(set) var pixelFormat: OSType?
    var outcome = RecordingMediaOutcome(
        finalURL: URL(fileURLWithPath: "/tmp/recording.mp4"), mediaKind: .video,
        screenIntervals: [], capturedWindow: nil, recoveryState: .none,
        videoDroppedFrames: 0, videoFailureDescription: nil, safetyCleanupDiagnostic: nil
    )
    private(set) var audioBlocks: [MixedAudioBlock] = []
    private(set) var finishCount = 0
    private(set) var videoFrames: [ScreenVideoFrame] = []
    private(set) var enqueueAudioOnMainThread: [Bool] = []
    private(set) var enqueueVideoOnMainActor: [Bool] = []
    private(set) var screenUnavailableCount = 0
    private(set) var screenRequests: [(requested: Bool, revision: CaptureFilterRevision?, window: RecordedTeamsWindowIdentity?)] = []
    private(set) var events: [String] = []
    private(set) var handlerInstallCount = 0
    private var handler: (@Sendable (RecordingVideoEvent) -> Void)?

    func configure(outputs: RecordingOutputURLs, sourceSessionID: UUID, epoch: UInt64, revision: CaptureFilterRevision, pixelFormat: OSType) {
        self.outputs = outputs
        self.sourceSessionID = sourceSessionID
        self.epoch = epoch
        self.revision = revision
        self.pixelFormat = pixelFormat
    }

    func setVideoEventHandler(_ handler: (@Sendable (RecordingVideoEvent) -> Void)?) {
        self.handler = handler
        handlerInstallCount += 1
        events.append(handler == nil ? "handler-clear" : "handler-install")
    }

    func enqueueAudio(_ block: MixedAudioBlock) {
        lock.lock()
        audioBlocks.append(block)
        enqueueAudioOnMainThread.append(Thread.isMainThread)
        events.append("audio")
        lock.unlock()
    }

    func enqueueVideo(_ frame: ScreenVideoFrame) {
        lock.lock()
        videoFrames.append(frame)
        enqueueVideoOnMainActor.append(Thread.isMainThread)
        events.append("video")
        let shouldBlock = blockVideoEnqueue
        let semaphore = shouldBlock ? DispatchSemaphore(value: 0) : nil
        blockedVideoEnqueue = semaphore
        lock.unlock()
        videoEnqueueStarted.signal()
        guard shouldBlock else { return }
        semaphore?.wait()
    }

    func waitForVideoEnqueueStart() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.videoEnqueueStarted.wait()
                continuation.resume()
            }
        }
    }

    func releaseBlockedVideoEnqueue() {
        lock.lock()
        let semaphore = blockedVideoEnqueue
        blockedVideoEnqueue = nil
        lock.unlock()
        semaphore?.signal()
    }
    func setScreenCaptureRequested(_ requested: Bool, expectedRevision: CaptureFilterRevision?, window: RecordedTeamsWindowIdentity?) {
        screenRequests.append((requested, expectedRevision, window))
    }
    func markScreenSourceUnavailable() { screenUnavailableCount += 1 }
    func finish() async throws -> RecordingMediaOutcome { finishCount += 1; events.append("finish"); return outcome }
    func emitCurrent(
        _ kind: RecordingVideoEventKind,
        filterRevision: CaptureFilterRevision? = nil,
        acceptedFrameRevision: CaptureFilterRevision? = nil
    ) {
        guard let sourceSessionID, let epoch else { return }
        handler?(RecordingVideoEvent(
            sourceSessionID: sourceSessionID,
            recordingEpoch: epoch,
            kind: kind,
            filterRevision: filterRevision,
            acceptedFrameRevision: acceptedFrameRevision
        ))
    }
}

private final class FakeWriterFactory {
    private(set) var createCount = 0
    private(set) var writers: [FakeWriter] = []
    private(set) var requestedURLs: [URL] = []

    func makeWriter(url: URL) throws -> MixedAudioWriting {
        createCount += 1
        requestedURLs.append(url)
        let writer = FakeWriter()
        writers.append(writer)
        return writer
    }
}

private final class FakeVirtualMicPublisher: VirtualMicPublishing {
    private(set) var state: VirtualMicPublisherState = .stopped
    var becomeUnavailableOnPublish = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var muteCalls: [Bool] = []
    private(set) var publishedLeft: [[Float]] = []
    private(set) var publishedRight: [[Float]] = []

    func start() {
        startCount += 1
        state = .ready
    }

    func publishMicrophone(left: [Float], right: [Float]) {
        publishedLeft.append(left)
        publishedRight.append(right)
        if becomeUnavailableOnPublish {
            state = .unavailable
        }
    }

    func setMuted(_ muted: Bool) {
        muteCalls.append(muted)
    }

    func stop() {
        stopCount += 1
        state = .stopped
    }
}

private final class URLBox {
    var value: URL?
}

private enum FakeFailure: Error {
    case writerOpen
}

private func XCTAssertThrowsErrorAsync(
    _ expression: @autoclosure () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {}
}

private final class WebinarTestDestination: RecordingDestinationStoring {
    let currentIdentity: RecordingDestinationIdentity? = .init(id: UUID())
    let url: URL
    init(url: URL) { self.url = url }
    func restore(defaultURL: URL) -> RecordingDestinationSelection {
        .init(identity: currentIdentity, url: url, state: .ready)
    }
    func save(_ url: URL) throws { XCTAssertEqual(url, self.url) }
    func access(identity: RecordingDestinationIdentity) throws -> RecordingDestinationAccess {
        XCTAssertEqual(identity, currentIdentity)
        return .init(url: url, close: {})
    }
    func prune(keeping: Set<RecordingDestinationIdentity>) {}
}
