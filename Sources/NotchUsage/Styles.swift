import SwiftUI
import AppKit

/// Press feedback for every button: scale in on .easeOut(0.1), spring back on
/// release. Under Reduce Motion the scale is skipped; the opacity dip stays.
func pressScale(pressed: Bool, iconOnly: Bool, reduceMotion: Bool) -> Double {
    if reduceMotion || !pressed { return 1 }
    return iconOnly ? 0.96 : 0.97
}

struct PressableStyle: ButtonStyle {
    var iconOnly = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(pressScale(pressed: configuration.isPressed,
                                    iconOnly: iconOnly,
                                    reduceMotion: reduceMotion))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(configuration.isPressed
                       ? .easeOut(duration: 0.1)
                       : .spring(response: 0.2, dampingFraction: 1.0),
                       value: configuration.isPressed)
    }
}

/// Hover highlight: appears instantly, fades out over 0.12 s. `forced` draws
/// the hovered state for --render-states.
struct HoverHighlight<S: Shape>: ViewModifier {
    let shape: S
    var fill: Double = 0.08
    var padding: EdgeInsets = .init(top: 4, leading: 6, bottom: 4, trailing: 6)
    var forced = false
    @State private var hovered = false

    func body(content: Content) -> some View {
        let on = hovered || forced
        content
            .padding(padding)
            .background(shape.fill(.white.opacity(on ? fill : 0)))
            .animation(on ? nil : .easeOut(duration: 0.12), value: on)
            .onHover { hovered = $0 }
    }
}

extension View {
    /// Circular/capsule hover behind an icon button's label (the padding grows
    /// the hit target along with the visual).
    func hoverPill() -> some View {
        modifier(HoverHighlight(shape: Capsule()))
    }
}

/// Full-row hover for rows that open a details area: white 0.04 at 6 pt radius,
/// instant in / 0.12 s out, pointing-hand cursor.
struct RowHover: ViewModifier {
    var forced = false
    @State private var hovered = false

    func body(content: Content) -> some View {
        let on = hovered || forced
        content
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(.white.opacity(on ? 0.04 : 0)))
            .animation(on ? nil : .easeOut(duration: 0.12), value: on)
            .onHover { h in
                hovered = h
                if h { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
    }
}

/// Row-details transition: the content fades in over 0.15 s after a 0.05 s
/// delay and slides 4 pt down to rest; on collapse it fades out in 0.08 s
/// before the height (animated separately on a spring) closes.
extension AnyTransition {
    static var details: AnyTransition {
        .asymmetric(
            insertion: .opacity
                .combined(with: .offset(y: -4))
                .animation(.easeOut(duration: 0.15).delay(0.05)),
            removal: .opacity.animation(.easeOut(duration: 0.08))
        )
    }
}

/// Refresh-spinner gating: a spinner for a sub-0.3 s refresh reads as noise, so
/// don't show it at all; once shown, hold it at least 0.5 s so it can't flicker.
/// `now` is injected (monotonic seconds) so the rule is unit-testable.
struct SpinnerGate {
    private(set) var visible = false
    private var refreshStart: TimeInterval?
    private var shownAt: TimeInterval?

    mutating func update(refreshing: Bool, now: TimeInterval) {
        if refreshing, refreshStart == nil { refreshStart = now }
        if !refreshing { refreshStart = nil }
        if refreshing, !visible, let s = refreshStart, now - s >= 0.3 {
            visible = true
            shownAt = now
        }
        if !refreshing, visible, let s = shownAt, now - s >= 0.5 {
            visible = false
            shownAt = nil
        }
    }
}
