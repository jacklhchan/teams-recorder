#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp

@MainActor
private final class WordWindowFixture: ObservableObject {
    @Published var line = CaptionReviewLine(prefix: "我：", parts: [.init(id: 0, original: "forty", text: "Forti")])
    @Published var visible = true
    var submitted: String?
}

private struct WordWindowRoot: View {
    @ObservedObject var data: WordWindowFixture

    var body: some View {
        CaptionWindowPresentation(
            modelTitle: "Test", status: "", rows: [], confirmed: data.visible ? "我：forty" : "",
            provisional: "", effectiveText: "", reviewed: data.visible ? data.line.text : "",
            reviewStatus: "", reviewLines: data.visible ? [data.line] : [],
            resolveWord: { id, part, decision in
                guard data.visible, id == data.line.id, part == 0 else { throw CaptionWordError.stale }
                switch decision {
                case .edit(let value): data.submitted = value
                case .discard:
                    let original = data.line.parts[part].original
                    data.line.parts[part].text = original
                }
            },
            reviewedProvisional: data.visible ? nil : "我：Forti"
        )
    }
}

@MainActor
final class CaptionWordEditorWindowTests: XCTestCase {
    func testSpeakerNameCanBeEditedByClickingTheCaptionLabel() async throws {
        try XCTSkipIf(NSScreen.main == nil, "This interaction needs a macOS window-server display.")
        var submitted: [String] = []
        let row = CaptionUtterance(id: "t1", text: "OK", speaker: "對方 1", speakerId: "remote-1")
        let view = CaptionWindowPresentation(modelTitle: "Qwen", status: "", rows: [row], confirmed: row.line,
                                             provisional: "", effectiveText: row.line, reviewed: nil, reviewStatus: "",
                                             speakers: [.init(id: "remote-1", name: "對方 1")],
                                             renameSpeaker: { submitted = [$0, $1] })
        let window = CaptionWidgetWindow(content: view)
        defer { window.close() }
        window.resizeCard(expanded: true, animated: false)
        window.makeKeyAndOrderFront(nil)
        try await pressCaptionButton("caption.speaker.t1")
        let field = try await fieldEditor(in: window)
        let editor = try XCTUnwrap(field)
        editor.selectAll(nil)
        editor.insertText("Alice", replacementRange: editor.selectedRange())
        try await pressCaptionButton("caption.speaker.save")
        XCTAssertEqual(submitted, ["remote-1", "Alice"])
    }

    func testDetachedWordEditorKeepsTypingWhenItsTurnDisappearsAndReturns() async throws {
        try XCTSkipIf(NSScreen.main == nil, "This interaction needs a macOS window-server display.")
        let data = WordWindowFixture()
        let window = CaptionWidgetWindow(content: WordWindowRoot(data: data))
        defer { window.close() }
        window.resizeCard(expanded: true, animated: false)
        window.makeKeyAndOrderFront(nil)

        try await pressCaptionButton("caption.word.\(data.line.id).0")
        try await pressCaptionButton("caption.word.edit")
        guard let editor = try await fieldEditor(in: window) else {
            return XCTFail("The word editor did not receive keyboard focus")
        }
        editor.selectAll(nil)
        editor.insertText("FortiGate", replacementRange: editor.selectedRange())
        data.visible = false
        try await Task.sleep(for: .milliseconds(100))
        try await pressCaptionButton("caption.word.save")
        XCTAssertNil(data.submitted)
        XCTAssertEqual(editor.string, "FortiGate")
        XCTAssertNotNil(window.attachedSheet)
        data.visible = true
        try await Task.sleep(for: .milliseconds(100))
        try await pressCaptionButton("caption.word.save")
        XCTAssertEqual(data.submitted, "FortiGate")
    }

    func testDiscardFromPopoverRestoresOriginalWithReducedMotion() async throws {
        try XCTSkipIf(NSScreen.main == nil, "This interaction needs a macOS window-server display.")
        let data = WordWindowFixture()
        let window = CaptionWidgetWindow(content: WordWindowRoot(data: data)
            .environment(\.recorderReduceMotionOverride, true))
        defer { window.close() }
        window.resizeCard(expanded: true, animated: false)
        window.makeKeyAndOrderFront(nil)

        XCTAssertEqual(data.line.parts[0].text, "Forti")
        try await pressCaptionButton("caption.word.\(data.line.id).0")
        XCTAssertEqual(data.line.parts[0].text, "Forti")
        try await pressCaptionButton("caption.word.discard")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while data.line.parts[0].text != "forty", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(data.line.parts[0].text, "forty")
        XCTAssertNil(window.attachedSheet)
    }

    private func fieldEditor(in window: NSWindow) async throws -> NSTextView? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        repeat {
            if let field = window.attachedSheet?.firstResponder as? NSTextView { return field }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return nil
    }

}

@MainActor
extension XCTestCase {
    func pressCaptionButton(_ id: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        repeat {
            for window in NSApp.windows where window.isVisible {
                guard let root = window.contentView,
                      let marker = marker(id + ".marker", in: root) else { continue }
                if let action = marker as? RecorderSettingsAccessibilityMarkerView {
                    if action.accessibilityPerformPress() { return }
                    continue
                }
                let location = marker.convert(CGPoint(x: marker.bounds.midX, y: marker.bounds.midY), to: nil)
                let down = try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                let up = try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseUp, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
                NSApp.postEvent(up, atStart: true)
                window.sendEvent(down)
                if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
                    window.sendEvent(release)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        throw NSError(domain: "CaptionWordEditorWindowTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Missing control " + id])
    }

    private func marker(_ id: String, in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == id { return view }
        for child in view.subviews {
            if let match = marker(id, in: child) { return match }
        }
        return nil
    }
}
#endif
