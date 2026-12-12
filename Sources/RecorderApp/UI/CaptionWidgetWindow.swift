import AppKit
import SwiftUI

@MainActor
final class CaptionWidgetWindow: NSWindow {
    static let compactSize = NSSize(width: 344, height: 100)
    private var expandedSize = NSSize(width: 560, height: 450)
    override var canBecomeKey: Bool { true }
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.24 }

    init<Content: View>(content: Content) {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let size = Self.compactSize
        let frame = NSRect(x: area.maxX - size.width - 16, y: area.maxY - size.height - 12,
                           width: size.width, height: size.height)
        super.init(contentRect: frame, styleMask: [.borderless, .closable], backing: .buffered, defer: false)
        title = "Live Transcript"
        level = .normal
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true

        let glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 18
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true

        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = glass.bounds
        host.autoresizingMask = [.width, .height]
        glass.addSubview(host)
        contentView = glass
    }

    func resizeCard(expanded: Bool, animated: Bool) {
        if !expanded { expandedSize = frame.size }
        let old = frame
        let screenArea = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? old
        let requested = expanded ? expandedSize : Self.compactSize
        let width = min(requested.width, screenArea.width)
        let height = min(requested.height, screenArea.height)
        let target = NSRect(x: max(screenArea.minX, min(old.maxX - width, screenArea.maxX - width)),
                            y: max(screenArea.minY, min(old.maxY - height, screenArea.maxY - height)),
                            width: width, height: height)
        minSize = .zero
        if expanded { styleMask.insert(.resizable) } else { styleMask.remove(.resizable) }
        setFrame(target, display: true, animate: animated && isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if expanded { minSize = NSSize(width: 340, height: 260) }
    }
}

struct CompactCaptionCard: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    @State private var hovering = false
    let confirmed: String
    let partial: String
    let status: String
    var controls: CaptionTransportControls?
    var speakerLabels: [String] = []
    let expand: () -> Void

    static func latestLine(confirmed: String, partial: String, speakerLabels: [String] = []) -> (speaker: String, text: String) {
        let source = partial.isEmpty ? confirmed : partial
        var last = source[...]
        while last.last?.isNewline == true { last = last.dropLast() }
        let line = last.lastIndex(of: "\n").map { last[last.index(after: $0)...] } ?? last
        for speaker in ["我", "對方"] + speakerLabels where line.hasPrefix(speaker + "：") {
            return (speaker, LiveCaptionPresentation.display(String(line.dropFirst(speaker.count + 1))))
        }
        return ("", LiveCaptionPresentation.display(String(line)))
    }

    var body: some View {
        let latest = Self.latestLine(confirmed: confirmed, partial: partial, speakerLabels: speakerLabels)
        VStack(spacing: 0) {
            expandButton(latest)
            if let controls {
                Divider()
                controls.padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
    }

    private func expandButton(_ latest: (speaker: String, text: String)) -> some View {
        let warning = controls?.inputWarning
        let fallback = latest.text.isEmpty ? (status.isEmpty ? "等候語音…" : status) : latest.text
        let message = warning?.message ?? (controls?.state == .failed ? status : fallback)
        return Button(action: expand) {
            HStack(alignment: .center, spacing: 11) {
                Image(systemName: warning == nil ? "waveform" : "exclamationmark.triangle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(warning == nil ? Color.accentColor : Color.orange)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("即時字幕").font(.subheadline.weight(.semibold))
                        if warning == nil && !latest.speaker.isEmpty {
                            Text(latest.speaker).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
                            .frame(width: 22, height: 22)
                            .background(Color.accentColor.opacity(hovering ? 0.12 : 0), in: Circle())
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
                            .accessibilityHidden(true)
                    }
                    Text(message)
                        .font(.system(size: 15))
                        .foregroundStyle(latest.text.isEmpty ? .secondary : .primary)
                        .lineLimit(2)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 15)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .simultaneousGesture(WindowDragGesture())
        .accessibilityLabel("展開即時字幕")
        .accessibilityValue(message)
        .accessibilityIdentifier("caption.expand")
        .help("按一下展開逐字稿；拖動可移動字幕卡")
    }
}
