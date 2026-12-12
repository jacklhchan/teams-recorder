import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp

@MainActor
final class PostMeetingReviewRenderTests: XCTestCase {
    func testPreviewAndConfirmationUseTheVisibleTranscriptWithNoLiveClipboardOrProvider() async throws {
        let initial = "Synthetic transcript before editing."
        let replacement = "Synthetic transcript after editing."
        var confirmed: [String] = []
        let sheet = PostMeetingReviewSheet(
            preview: .init(id: UUID(), title: "Synthetic meeting", transcript: initial),
            instructions: "List actions", pluginAvailable: false, localOnly: false,
            openTranscript: {}, reload: { replacement },
            confirm: { confirmed.append($0); return nil }, close: {}
        )
        let (view, window) = host(sheet)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        let editor = try XCTUnwrap(descendantView("recorder.teams.post-meeting.preview", in: view) as? NSTextView)
        XCTAssertFalse(editor.isEditable)
        XCTAssertTrue(editor.isSelectable)
        XCTAssertEqual(editor.string, initial)
        XCTAssertTrue(confirmed.isEmpty)
        try pressAccessibilityButton("recorder.teams.post-meeting.reload", in: view)
        for _ in 0..<50 {
            if (descendantView("recorder.teams.post-meeting.preview", in: view) as? NSTextView)?.string == replacement {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
            window.layoutIfNeeded()
        }
        let reloadedEditor = try XCTUnwrap(descendantView("recorder.teams.post-meeting.preview", in: view) as? NSTextView)
        XCTAssertEqual(reloadedEditor.string, replacement)
        try pressAccessibilityButton("recorder.teams.post-meeting.confirm", in: view)
        for _ in 0..<25 where confirmed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(confirmed, [replacement])
    }

    func testSettingsRequireExplicitOptInAndPersistTheChoice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, providerRepository: RecordingProviderRepository(),
                             appPaths: AppPaths(homeDirectory: root, applicationSupportRoot: root),
                             inputDevices: { [] }, defaultInputDeviceID: { nil },
                             performStartupWork: false, initialOutputFolder: root)
        defer { model.shutdown() }
        let (view, window) = host(PostMeetingSettingsControls(model: model).frame(width: 560))
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        XCTAssertFalse(model.teamsPostMeetingEnabled)
        try await Task.sleep(for: .milliseconds(150))
        window.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        try await press("recorder.teams.post-meeting.enabled.marker", in: view, window: window)
        XCTAssertTrue(model.teamsPostMeetingEnabled)
        XCTAssertTrue(defaults.bool(forKey: "teamsPostMeetingEnabled"))
        XCTAssertFalse(model.autoTeamsNotesEnabled)
        let toggleID = "recorder.teams.post-meeting.codex.enabled.marker"
        XCTAssertNotNil(descendantView(toggleID, in: view))
        if descendantView(toggleID, in: view) != nil {
            try await press(toggleID, in: view, window: window)
            XCTAssertTrue(defaults.bool(forKey: "teamsAutoNotesEnabled"))
            model.teamsNotesTemplate = .customer
            XCTAssertEqual(defaults.string(forKey: "teamsNotesTemplate"), "Customer")
        }
        try await press("recorder.teams.post-meeting.enabled.marker", in: view, window: window)
        XCTAssertFalse(model.teamsPostMeetingEnabled)
        XCTAssertFalse(model.autoTeamsNotesEnabled)
        XCTAssertNil(defaults.object(forKey: "teamsAutoNotesSince"))
    }

    private func host<Content: View>(_ content: Content) -> (NSView, NSWindow) {
        let view = NSHostingView(rootView: content)
        let frame = NSRect(x: 0, y: 0, width: 620, height: 520)
        view.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.contentView = view
        window.alphaValue = 0
        window.orderBack(nil)
        window.layoutIfNeeded()
        view.layoutSubtreeIfNeeded()
        return (view, window)
    }

    private func descendantView(_ identifier: String, in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == identifier { return view }
        return view.subviews.lazy.compactMap { self.descendantView(identifier, in: $0) }.first
    }

    private func pressAccessibilityButton(_ identifier: String, in root: NSView) throws {
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        func find(_ object: NSObject) -> NSObject? {
            if let element = object as? any NSAccessibilityElementProtocol,
               element.accessibilityIdentifier?() == identifier,
               object.responds(to: pressSelector) {
                return object
            }
            guard object.responds(to: childrenSelector) else { return nil }
            let children = object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
            return children.lazy.compactMap(find).first
        }
        let target = try XCTUnwrap(find(root), "Missing accessible button: \(identifier)")
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        let performPress = unsafeBitCast(target.method(for: pressSelector), to: Press.self)
        XCTAssertTrue(performPress(target, pressSelector), "Could not activate: \(identifier)")
    }

    private func press(_ id: String, in view: NSView, window: NSWindow) async throws {
        let marker = try XCTUnwrap(descendantView(id, in: view))
        let point = marker.convert(NSPoint(x: marker.bounds.midX, y: marker.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
            window.sendEvent(up)
        }
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
    }
}
