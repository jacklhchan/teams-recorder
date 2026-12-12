import Foundation
import SwiftUI

private struct RecorderReduceMotionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct RecorderReduceTransparencyOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    var recorderReduceMotionOverride: Bool? {
        get { self[RecorderReduceMotionOverrideKey.self] }
        set { self[RecorderReduceMotionOverrideKey.self] = newValue }
    }

    var recorderReduceTransparencyOverride: Bool? {
        get { self[RecorderReduceTransparencyOverrideKey.self] }
        set { self[RecorderReduceTransparencyOverrideKey.self] = newValue }
    }
}

struct RecorderMotionPolicy: Equatable, Sendable {
    let pressedScale: Double
    let pressDuration: TimeInterval
    let releaseDuration: TimeInterval
    let statusDuration: TimeInterval
    let revealDuration: TimeInterval
    let revealOffset: Double
    let drawsCompletionStroke: Bool
    let travelsIndeterminateSegment: Bool

    static func make(reduceMotion: Bool) -> Self {
        reduceMotion
            ? .init(pressedScale: 1, pressDuration: 0, releaseDuration: 0, statusDuration: 0.16, revealDuration: 0.16, revealOffset: 0, drawsCompletionStroke: false, travelsIndeterminateSegment: false)
            : .init(pressedScale: 0.975, pressDuration: 0.08, releaseDuration: 0.18, statusDuration: 0.18, revealDuration: 0.26, revealOffset: 6, drawsCompletionStroke: true, travelsIndeterminateSegment: true)
    }
}

extension RecorderMotionPolicy {
    /// Animate only the incoming view. The previous route and its controls are removed immediately.
    func pageAppearance(at progress: Double) -> (opacity: Double, offset: CGFloat) {
        let remaining = 1 - min(1, max(0, progress))
        return (revealOffset == 0 ? 1 : 1 - 0.38 * remaining, revealOffset * remaining)
    }
}

private struct RecorderPageChange<Value: Equatable>: ViewModifier {
    let selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.recorderReduceMotionOverride) private var override

    func body(content: Content) -> some View {
        let reduced = override ?? reduceMotion
        let policy = RecorderMotionPolicy.make(reduceMotion: reduced)
        if reduced {
            content
        } else {
            content.keyframeAnimator(initialValue: 1.0, trigger: selection) { view, progress in
                let appearance = policy.pageAppearance(at: progress)
                view.opacity(appearance.opacity).offset(y: appearance.offset)
            } keyframes: { _ in
                MoveKeyframe(0.0)
                CubicKeyframe(1.0, duration: policy.revealDuration)
            }
        }
    }
}

extension View {
    func recorderPageChange<Value: Equatable>(on selection: Value) -> some View {
        modifier(RecorderPageChange(selection: selection))
    }
}
