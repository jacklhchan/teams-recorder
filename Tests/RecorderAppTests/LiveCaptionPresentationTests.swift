import XCTest
@testable import RecorderApp

final class LiveCaptionPresentationTests: XCTestCase {
    func testOnlyLongRunsOfCantoneseAreFoldedForDisplay() {
        for (phrase, suffix) in [("期", "終"), ("咁 樣 嘅 ", "跟住"), ("咁樣嘅，", "之後")] {
            let run = String(repeating: phrase, count: 23)
            let shown = LiveCaptionPresentation.display("開頭" + run + suffix)
            XCTAssertEqual(shown, "開頭" + phrase + "〔重複已摺疊〕" + suffix)
        }
        for original in ["係係係", "好好好好好", "120000000", "ABCABCABCABCABCABC", "甲乙\n甲乙\n甲乙\n甲乙\n甲乙\n甲乙"] {
            XCTAssertEqual(LiveCaptionPresentation.display(original), original)
        }
    }

    func testPartialStartsImmediatelyRevisesAndCatchesUpInFourFrames() {
        var stream = CaptionPreview()
        stream.update("明天會開會")
        XCTAssertFalse(stream.visible.isEmpty)
        XCTAssertNotEqual(stream.visible, "明天會開會")
        stream.update("明日喺九龍灣開會")
        for _ in 0..<4 { stream.advance() }
        XCTAssertEqual(stream.visible, "明日喺九龍灣開會")
        stream.update("好")
        XCTAssertEqual(stream.visible, "好")
        stream.update("")
        XCTAssertEqual(stream.visible, "")
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension LiveCaptionPresentationTests {
    @MainActor
    private func captionScroller(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = captionScroller(in: child) { return scroll }
        }
        return nil
    }

    @MainActor
    func testWindowControlsFitInRegularAndNarrowLayouts() async throws {
        for (scheme, size, name) in [(ColorScheme.dark, NSSize(width: 560, height: 450), "dark"),
                                     (.light, NSSize(width: 340, height: 320), "compact")] {
            let frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            let host = NSHostingView(rootView: CaptionWindowFixture().environment(\.colorScheme, scheme))
            host.sizingOptions = []
            host.frame = frame
            window.contentView = host
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size)

            let scroll = try XCTUnwrap(captionScroller(in: host))
            let viewport = scroll.convert(scroll.bounds, to: host)
            XCTAssertGreaterThan(viewport.height, 100)
            XCTAssertGreaterThan(viewport.minY, 0)
            XCTAssertLessThan(viewport.maxY, host.bounds.maxY)
            if let path = ProcessInfo.processInfo.environment["RECORDER_CAPTION_PREVIEW_DIR"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("caption-\(name).png"))
            }
        }
    }
}
#endif

#if DEBUG
@MainActor
private final class StreamingCaptionFixture: ObservableObject {
    @Published var sentences = ["第一句"]
    @Published var partial = ""
}

private struct StreamingCaptionView: View {
    @ObservedObject var stream: StreamingCaptionFixture

    var body: some View {
        let confirmed = stream.sentences.joined(separator: "\n")
        CaptionWindowPresentation(modelTitle: "Qwen", status: "正在辨識", rows: [],
                                  confirmed: confirmed, provisional: stream.partial, effectiveText: confirmed,
                                  reviewed: nil, reviewStatus: "")
    }
}

extension LiveCaptionPresentationTests {
    @MainActor
    func testStreamingWindowFollowsConfirmedAndGrowingProvisionalText() async throws {
        let stream = StreamingCaptionFixture()
        let host = NSHostingView(rootView: StreamingCaptionView(stream: stream))
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 340, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        func assertAtBottom(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await Task.sleep(for: .milliseconds(350))
            let scroll = try XCTUnwrap(captionScroller(in: host), file: file, line: line)
            let document = try XCTUnwrap(scroll.documentView, file: file, line: line)
            let visible = document.visibleRect
            XCTAssertGreaterThan(document.bounds.height, visible.height + 30, file: file, line: line)
            let gap = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            XCTAssertLessThanOrEqual(gap, 3, "Newest text is outside the viewport", file: file, line: line)
        }
        try await Task.sleep(for: .milliseconds(100))
        stream.sentences += (1...40).map { "對方：第\($0)句已確認字幕" }
        try await assertAtBottom()
        stream.partial = "我：" + (1...32).map { "第\($0)段廣東話" }.joined()
        try await assertAtBottom()
        stream.partial += (33...64).map { "第\($0)段正在辨識" }.joined()
        try await assertAtBottom()
        stream.sentences.append(stream.partial)
        stream.partial = ""
        try await assertAtBottom()
    }
}
#endif

#if DEBUG
extension LiveCaptionPresentationTests {
    @MainActor
    func testCaptionOpensAsTransparentCompactWindow() async throws {
        let captions = MeetingCaptions(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        let existingWindows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        captions.showWindow()
        defer { captions.closeWindow() }
        let window = try XCTUnwrap(NSApp.windows.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0.isVisible && $0.title == "Live Transcript"
        })
        XCTAssertFalse(window.isOpaque)
        XCTAssertEqual(window.level, .normal)
        XCTAssertLessThanOrEqual(window.frame.width, 360)
        XCTAssertLessThanOrEqual(window.frame.height, 120)
        XCTAssertEqual(window.backgroundColor, .clear)
        let glass = try XCTUnwrap(window.contentView as? NSVisualEffectView)
        XCTAssertEqual(glass.blendingMode, .behindWindow)
        let frame = window.frame
        func waitForSize(_ ready: (NSRect) -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !ready(window.frame), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        captions.setWindowExpanded(true)
        try await waitForSize { $0.width > frame.width && $0.height > frame.height }
        XCTAssertGreaterThan(window.frame.width, frame.width)
        XCTAssertGreaterThan(window.frame.height, frame.height)
        XCTAssertEqual(window.frame.maxX, frame.maxX, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, frame.maxY, accuracy: 1)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        captions.setWindowExpanded(false)
        try await waitForSize { $0 == frame }
        XCTAssertEqual(window.frame, frame)
        XCTAssertFalse(window.styleMask.contains(.resizable))
    }
}
#endif

#if DEBUG
extension LiveCaptionPresentationTests {
    @MainActor
    func testCompactShowsNewestSpeakerAndUpdatesTheirPartialText() {
        let confirmed = "我：上個議程完咗。\n對方：好。\n"
        let live = CompactCaptionCard.latestLine(confirmed: confirmed, partial: "我：下一個議程")
        XCTAssertEqual(live.speaker, "我")
        XCTAssertEqual(live.text, "下一個議程")
        let done = CompactCaptionCard.latestLine(confirmed: confirmed, partial: "")
        XCTAssertEqual(done.speaker, "對方")
        XCTAssertEqual(done.text, "好。")
    }
}
#endif
