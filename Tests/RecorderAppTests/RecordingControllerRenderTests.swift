import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp

@MainActor
final class RecordingControllerRenderTests: XCTestCase {
    func testSyntheticClickSuppliesReleaseDuringSynchronousTracking() throws {
        let frame = NSRect(x: 0, y: 0, width: 140, height: 60)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let recorder = TrackingProbe(frame: frame)
        window.contentView = recorder
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try PanelRenderHost.sendEvents(to: recorder, in: window)
        XCTAssertEqual(recorder.received, ["down", "tracked-up"])

        recorder.tracksRelease = false
        recorder.received.removeAll()
        try PanelRenderHost.sendEvents(to: recorder, in: window)
        XCTAssertEqual(recorder.received, ["down", "up"])
    }

    private final class TrackingProbe: NSView {
        var tracksRelease = true
        var received: [String] = []
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            received.append("down")
            guard tracksRelease else { return }
            // Emulate a native control that tracks until release, but bound the
            // wait so a regression fails here instead of hanging the suite.
            guard let up = window?.nextEvent(matching: .leftMouseUp, until: Date().addingTimeInterval(0.4),
                                             inMode: .eventTracking, dequeue: true) else {
                return XCTFail("Missing mouse-up during synchronous tracking")
            }
            // A queued event may be reconstructed by AppKit. Identify this pair
            // by its shared timestamp, independent of window coordinate conversion.
            XCTAssertEqual(up.timestamp, event.timestamp, accuracy: 0.000_001)
            received.append("tracked-up")
        }

        override func mouseUp(with event: NSEvent) { received.append("up") }
    }

    func testSpeakerTurnButtonsPlayCorrectSavedTime() throws {
        var requested: [Double] = []
        let text = "[00:00:01] Speaker A：Hello\n[00:00:33] Jack：第二項"
        let host = PanelRenderHost(rootView: SpeakerTurnsView(text: .constant(text), report: nil)
            .environment(\.playTranscriptTurn, { requested.append($0) })
            .frame(width: 530, height: 250), size: .init(width: 530, height: 250))
        defer { host.close() }
        let deadline = Date().addingTimeInterval(3)
        while !host.contains("recorder.transcript.turn.1.marker"), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        XCTAssertTrue(host.boundsContain("recorder.transcript.turn.1"))
        try host.click("recorder.transcript.turn.1")
        XCTAssertEqual(requested, [33])
    }

    func testTranscriptCueClickSeeksToExactSeconds() throws {
        let timeline = PlaybackTimeline.make(sidecar: nil, quality: nil,
                                              text: "[00:01] First\n[00:08.5] 第二項", duration: 20)
        var requested: [Double] = []
        let host = PanelRenderHost(rootView: PlaybackTranscriptSidebar(timeline: timeline, progress: 1.5,
            seek: { requested.append($0) }), size: .init(width: 340, height: 230))
        defer { host.close() }
        try host.click("recorder.playback.cue.1")
        XCTAssertEqual(requested, [8.5])
    }

    func testFloatingPanelShowsThumbnailBelowScreenToggleWithoutClipping() throws {
        let image = NSImage(size: NSSize(width: 240, height: 135), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let presentation = RecordingControllerPresentation.make(
            snapshot: .init(isRecording: true, isFinalizing: false, startedAt: Date(),
                            showsTeamsScreenControl: true, screenRequested: true,
                            screenStatusText: TeamsScreenStatusText.capturing, screenToggleDisabled: false), now: Date())
        let host = PanelRenderHost(rootView: RecordingControllerPanelContent(
            presentation: presentation, stop: {}, toggleMicrophoneMute: {}, setScreenRequested: { _ in },
            systemLevel: .init(), microphoneLevel: .init(), isSystemConnected: true,
            isMicrophoneConnected: true, isMicrophoneMuted: false, isLocalMicrophoneMuted: false,
            panelState: .expanded, screenThumbnail: try XCTUnwrap(image)), size: .init(width: 390, height: 350))
        defer { host.close() }
        XCTAssertTrue(host.contains("recording-controller-screen-thumbnail.marker"))
        XCTAssertTrue(host.boundsContain("recording-controller-screen-thumbnail"))
        XCTAssertTrue(host.boundsContain(RecordingControllerAccessibility.screenToggleID))
        XCTAssertTrue(host.boundsContain(RecordingControllerAccessibility.stopID))
    }

    func testExpandedPanelKeepsRecordingIndicatorAndUsesCollapseEye() throws {
        let host = PanelRenderHost(
            rootView: RecordingControllerPanelFixture(state: .expanded),
            size: .init(width: 390, height: 180)
        )
        defer { host.close() }

        XCTAssertTrue(
            host.contains(
                "\(RecordingControllerAccessibility.recordingIndicatorID).marker"
            )
        )
        XCTAssertTrue(
            host.contains(
                "\(RecordingControllerAccessibility.panelToggleID).marker"
            )
        )
        XCTAssertFalse(
            host.contains(
                "\(RecordingControllerAccessibility.recordingIndicatorToggleID).marker"
            )
        )
    }

    func testProductionMicrophoneButtonMutesThenUnmutesRecorderLocally() async throws {
        let model = AppModel(
            inputDevices: { [] },
            defaultInputDeviceID: { nil },
            performStartupWork: false
        )
        model.resolvedCaptureSelection = .application(.init(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        ))
        let host = PanelRenderHost(
            rootView: RecordingControllerView(model: model),
            size: .init(width: 390, height: 180)
        )
        defer { host.close() }

        try host.click(RecordingControllerAccessibility.microphoneMuteID)
        await waitUntil { model.localMicMuted }
        try host.click(RecordingControllerAccessibility.microphoneMuteID)
        await waitUntil { !model.localMicMuted }

        XCTAssertFalse(model.localMicMuted)
    }

    func testActiveControllerRendersFixedBoundsAndInvokesStopOnce() throws {
        var stops = 0
        var microphoneMuteToggles = 0
        var screenRequests: [Bool] = []
        let presentation = RecordingControllerPresentation.make(
            snapshot: .init(isRecording: true, isFinalizing: false, startedAt: Date(), showsTeamsScreenControl: true, screenRequested: true, screenStatusText: TeamsScreenStatusText.capturing, screenToggleDisabled: false),
            now: Date()
        )
        let host = PanelRenderHost(
            rootView: RecordingControllerPanelContent(
                presentation: presentation,
                stop: { stops += 1 },
                toggleMicrophoneMute: { microphoneMuteToggles += 1 },
                setScreenRequested: { screenRequests.append($0) },
                systemLevel: .init(rms: -24, peak: -12, samples: [0.25, 0.5]),
                microphoneLevel: .init(rms: -18, peak: -6, samples: [0.35, 0.65]),
                isSystemConnected: true,
                isMicrophoneConnected: true,
                isMicrophoneMuted: false,
                isLocalMicrophoneMuted: false,
                panelState: .expanded
            ),
            size: .init(width: 390, height: 350)
        )
        defer { host.close() }

        XCTAssertEqual(host.frame.size, .init(width: 390, height: 350))
        XCTAssertTrue(host.contains(RecordingControllerAccessibility.systemWaveformID))
        XCTAssertTrue(host.contains(RecordingControllerAccessibility.microphoneWaveformID))
        XCTAssertTrue(host.boundsContain(RecordingControllerAccessibility.systemWaveformID))
        XCTAssertTrue(host.boundsContain(RecordingControllerAccessibility.microphoneWaveformID))
        XCTAssertTrue(host.boundsContain(RecordingControllerAccessibility.microphoneMuteID))
        for identifier in RecordingControllerAccessibility.allIDs {
            XCTAssertTrue(host.boundsContain(identifier), identifier)
        }
        try host.click(RecordingControllerAccessibility.stopID)
        try host.click(RecordingControllerAccessibility.microphoneMuteID)
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(microphoneMuteToggles, 1)
        XCTAssertTrue(screenRequests.isEmpty)
    }

    func testFinalizingRawEventsDoNotInvokeDisabledActions() throws {
        var stops = 0
        var screenRequests: [Bool] = []
        let presentation = RecordingControllerPresentation.make(
            snapshot: .init(isRecording: true, isFinalizing: true, startedAt: Date(), showsTeamsScreenControl: true, screenRequested: true, screenStatusText: TeamsScreenStatusText.unavailable, screenToggleDisabled: false),
            now: Date()
        )
        let host = PanelRenderHost(
            rootView: RecordingControllerPanelContent(
                presentation: presentation,
                stop: { stops += 1 },
                toggleMicrophoneMute: {},
                setScreenRequested: { screenRequests.append($0) },
                systemLevel: .init(rms: -24, peak: -12, samples: [0.25, 0.5]),
                microphoneLevel: .init(rms: -18, peak: -6, samples: [0.35, 0.65]),
                isSystemConnected: true,
                isMicrophoneConnected: true,
                isMicrophoneMuted: false,
                isLocalMicrophoneMuted: false,
                panelState: .expanded
            ),
            size: .init(width: 390, height: 180)
        )
        defer { host.close() }

        try host.rawClick(RecordingControllerAccessibility.stopID)
        try host.rawClick(RecordingControllerAccessibility.screenToggleID)
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(screenRequests.isEmpty)
    }

    func testDisconnectedTeamsOffersReconnectInRecordingPanel() {
        let presentation = RecordingControllerPresentation.make(snapshot: .init(
            isRecording: true, isFinalizing: false, startedAt: Date(), showsTeamsScreenControl: false,
            screenRequested: false, screenStatusText: TeamsScreenStatusText.off, screenToggleDisabled: false,
            healthWarningText: "Teams disconnected."), now: Date())
        let host = PanelRenderHost(rootView: RecordingControllerPanelContent(
            presentation: presentation, stop: {}, toggleMicrophoneMute: {}, setScreenRequested: { _ in },
            systemLevel: .init(), microphoneLevel: .init(), isSystemConnected: false,
            isMicrophoneConnected: true, isMicrophoneMuted: true, isLocalMicrophoneMuted: true,
            panelState: .expanded, reconnect: {}
        ), size: RecordingControllerPanel.panelSize)
        defer { host.close() }
        XCTAssertTrue(host.contains("recording-controller-reconnect.marker"))
    }

    func testExpandedPanelRendersLiveWarningButCollapsedPanelHidesIt() throws {
        let warning = "No system-audio signal has been detected for 10 seconds."
        let presentation = RecordingControllerPresentation.make(
            snapshot: .init(
                isRecording: true,
                isFinalizing: false,
                startedAt: Date(),
                showsTeamsScreenControl: false,
                screenRequested: false,
                screenStatusText: TeamsScreenStatusText.off,
                screenToggleDisabled: false,
                healthWarningText: warning
            ),
            now: Date()
        )

        let expandedHost = PanelRenderHost(
            rootView: RecordingControllerPanelContent(
                presentation: presentation,
                stop: {},
                toggleMicrophoneMute: {},
                setScreenRequested: { _ in },
                systemLevel: .init(),
                microphoneLevel: .init(),
                isSystemConnected: true,
                isMicrophoneConnected: true,
                isMicrophoneMuted: false,
                isLocalMicrophoneMuted: false,
                panelState: .expanded
            ),
            size: .init(width: 390, height: 180)
        )
        defer { expandedHost.close() }
        XCTAssertTrue(
            expandedHost.contains("\(RecorderActionID.recordingLiveWarning).marker")
        )

        let collapsedHost = PanelRenderHost(
            rootView: RecordingControllerPanelContent(
                presentation: presentation,
                stop: {},
                toggleMicrophoneMute: {},
                setScreenRequested: { _ in },
                systemLevel: .init(),
                microphoneLevel: .init(),
                isSystemConnected: true,
                isMicrophoneConnected: true,
                isMicrophoneMuted: false,
                isLocalMicrophoneMuted: false,
                panelState: .collapsed
            ),
            size: .init(width: 132, height: 40)
        )
        defer { collapsedHost.close() }
        XCTAssertFalse(
            collapsedHost.contains("\(RecorderActionID.recordingLiveWarning).marker")
        )
        XCTAssertTrue(
            collapsedHost.contains(
                "\(RecordingControllerAccessibility.runningID).marker"
            )
        )
        XCTAssertEqual(collapsedHost.frame.size, .init(width: 132, height: 40))
    }

    func testMotionAndTransparencyOverridesAreEmittedByPanelModifiers() {
        let presentation = RecordingControllerPresentation.make(snapshot: .init(isRecording: true, isFinalizing: false, startedAt: Date(), showsTeamsScreenControl: true, screenRequested: false, screenStatusText: TeamsScreenStatusText.off, screenToggleDisabled: false), now: Date())
        let identifiers = RecordingControllerAccessibility.allIDs
        let variants: [(Bool, Bool, String, String)] = [(false, false, "recorder.motion.scale", "recorder.glass.native"), (true, false, "recorder.motion.no-scale", "recorder.glass.native"), (false, true, "recorder.motion.scale", "recorder.glass.material-separator")]
        var baseline: [String: NSRect]?
        for (motion, transparency, expectedMotion, expectedGlass) in variants {
            XCTAssertEqual(RecordingControllerAccessibility.allIDs, identifiers)
            XCTAssertEqual(RecordingControllerAccessibility.stopLabel, "Stop recording")
            XCTAssertEqual(RecordingControllerAccessibility.screenCaptureLabel, "Capture Teams screen")
            XCTAssertEqual(RecordingControllerAccessibility.screenCaptureValue(isOn: false), "Off")
            XCTAssertEqual(RecordingControllerAccessibility.screenCaptureValue(isOn: true), "On")
            let host = PanelRenderHost(
                rootView: RecordingControllerPanelContent(
                    presentation: presentation,
                    stop: {},
                    toggleMicrophoneMute: {},
                    setScreenRequested: { _ in },
                    systemLevel: .init(rms: -24, peak: -12, samples: [0.25, 0.5]),
                    microphoneLevel: .init(rms: -18, peak: -6, samples: [0.35, 0.65]),
                    isSystemConnected: true,
                    isMicrophoneConnected: true,
                    isMicrophoneMuted: false,
                    isLocalMicrophoneMuted: false,
                    panelState: .expanded
                )
                .environment(\.recorderReduceMotionOverride, motion)
                .environment(\.recorderReduceTransparencyOverride, transparency),
                size: .init(width: 390, height: 180)
            )
            defer { host.close() }
            XCTAssertTrue(host.contains(expectedMotion))
            XCTAssertFalse(host.contains(expectedMotion == "recorder.motion.scale" ? "recorder.motion.no-scale" : "recorder.motion.scale"))
            XCTAssertTrue(host.contains(expectedGlass))
            XCTAssertFalse(host.contains(expectedGlass == "recorder.glass.native" ? "recorder.glass.material-separator" : "recorder.glass.native"))
            let frames = Dictionary(uniqueKeysWithValues: identifiers.compactMap { identifier in host.locationMarkerFrame(identifier).map { (identifier, $0) } })
            XCTAssertEqual(frames.count, identifiers.count)
            for identifier in identifiers { XCTAssertTrue(host.boundsContain(identifier), identifier) }
            if let baseline {
                for identifier in identifiers {
                    guard let expected = baseline[identifier], let actual = frames[identifier] else { XCTFail("missing \(identifier)"); continue }
                    XCTAssertEqual(actual.origin.x, expected.origin.x, accuracy: 0.001)
                    XCTAssertEqual(actual.origin.y, expected.origin.y, accuracy: 0.001)
                    XCTAssertEqual(actual.width, expected.width, accuracy: 0.001)
                    XCTAssertEqual(actual.height, expected.height, accuracy: 0.001)
                }
            } else { baseline = frames }
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}

@MainActor
private struct RecordingControllerPanelFixture: View {
    let state: FloatingPanelPresentationState

    var body: some View {
        RecordingControllerPanelContent(
            presentation: RecordingControllerPresentation.make(
                snapshot: .init(
                    isRecording: true,
                    isFinalizing: false,
                    startedAt: Date(),
                    showsTeamsScreenControl: false,
                    screenRequested: false,
                    screenStatusText: TeamsScreenStatusText.off,
                    screenToggleDisabled: false
                ),
                now: Date()
            ),
            stop: {},
            toggleMicrophoneMute: {},
            setScreenRequested: { _ in },
            systemLevel: .init(),
            microphoneLevel: .init(),
            isSystemConnected: true,
            isMicrophoneConnected: true,
            isMicrophoneMuted: false,
            isLocalMicrophoneMuted: false,
            panelState: state
        )
    }
}

@MainActor
private final class PanelRenderHost {
    private let hostingView: NSHostingView<AnyView>
    private let window: NSWindow

    init<Content: View>(rootView: Content, size: NSSize) {
        hostingView = NSHostingView(rootView: AnyView(rootView))
        let frame = NSRect(origin: .zero, size: size)
        hostingView.frame = frame
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        render()
    }

    var frame: NSRect { hostingView.frame }
    func contains(_ identifier: String) -> Bool { view(identifier) != nil }
    func close() { window.orderOut(nil); window.contentView = nil }
    func boundsContain(_ productionIdentifier: String) -> Bool { guard let view = locationMarker(for: productionIdentifier) else { return false }; return hostingView.bounds.contains(hostingView.convert(view.bounds, from: view)) }
    func locationMarkerFrame(_ productionIdentifier: String) -> NSRect? { guard let view = locationMarker(for: productionIdentifier) else { return nil }; return hostingView.convert(view.bounds, from: view) }
    func click(_ productionIdentifier: String) throws { try rawClick(productionIdentifier) }
    func rawClick(_ productionIdentifier: String) throws {
        let view = try XCTUnwrap(locationMarker(for: productionIdentifier), "missing marker for \(productionIdentifier)")
        try Self.sendEvents(to: view, in: window)
        render()
    }

    static func sendEvents(to view: NSView, in window: NSWindow) throws {
        let location = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: timestamp, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
        }
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        // AppKit can track synchronously inside mouseDown. Queue the release
        // first and dispatch it ourselves only if tracking did not consume it.
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(down)
        // The queue may copy the event and round its timestamp to nanoseconds.
        // Leave unrelated releases in the application queue.
        if let queued = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: false),
           queued.windowNumber == up.windowNumber,
           abs(queued.timestamp - up.timestamp) < 0.000_001,
           let release = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
            window.sendEvent(release)
        }
    }

    private func render() { RunLoop.main.run(until: Date().addingTimeInterval(0.03)); window.layoutIfNeeded(); hostingView.layoutSubtreeIfNeeded() }
    private func view(_ identifier: String) -> NSView? { allViews(hostingView).first { $0.accessibilityIdentifier() == identifier } }
    private func locationMarker(for productionIdentifier: String) -> NSView? { view("\(productionIdentifier).marker") }
    private func allViews(_ view: NSView) -> [NSView] {
        let children = view.subviews + ((view.accessibilityChildren() as? [NSView]) ?? [])
        return [view] + children.flatMap(allViews)
    }
}
