import SwiftUI

/// One vocabulary for the workspace, including the AppKit surfaces.
enum FlowMotion {
    static let press = Animation.easeOut(duration: 0.07)
    static let hover = Animation.easeOut(duration: 0.11)
    static let release = Animation.interactiveSpring(response: 0.21, dampingFraction: 0.90)
    static let selectionDuration: TimeInterval = 0.13
    static let selection = Animation.easeOut(duration: selectionDuration)
    static let navigation = Animation.interactiveSpring(response: 0.25, dampingFraction: 0.94)
    static let layout = Animation.interactiveSpring(response: 0.30, dampingFraction: 0.94)
    static let content = Animation.timingCurve(0.2, 0.75, 0.25, 1, duration: 0.17)
    static let reduced = Animation.easeOut(duration: 0.09)
    static let windowIn: TimeInterval = 0.22
    static let windowOut: TimeInterval = 0.15
    static let notchHoverDelay: TimeInterval = 0.12
    static let notchDismissDelay: TimeInterval = 0.30

    static func reveal(reduceMotion: Bool, distance: CGFloat = 6) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .opacity.combined(with: .offset(y: distance)),
            removal: .opacity.combined(with: .offset(y: distance / 2))
        )
    }

    // Start legibly even during key repeat. Never retain a departing page or editor.
    static let arrival = AnyTransition.asymmetric(
        insertion: .modifier(active: Arrival(opacity: 0.72), identity: Arrival(opacity: 1)),
        removal: .identity
    )

    private struct Arrival: ViewModifier {
        let opacity: Double
        func body(content: Content) -> some View { content.opacity(opacity) }
    }

    /// Call inside a disabled-actions transaction. Retarget from the presented
    /// value instead of queuing a second animation behind the first one.
    static func updateLayer(_ layer: CALayer, key: String, to target: Any, animated: Bool) {
        let current = (layer.presentation() ?? layer).value(forKey: key)
        layer.removeAnimation(forKey: key)
        layer.setValue(target, forKey: key)
        guard animated, let current else { return }
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = current
        animation.toValue = target
        animation.duration = selectionDuration
        animation.timingFunction = windowTiming(opening: true)
        layer.add(animation, forKey: key)
    }

    static func windowTiming(opening: Bool) -> CAMediaTimingFunction {
        opening ? CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.25, 1)
                : CAMediaTimingFunction(controlPoints: 0.4, 0, 0.8, 0.5)
    }
}

extension View {
    /// Scope to the changed decoration, never the entire scrolling page.
    func flowFeedback<Value: Equatable>(_ value: Value, animation: Animation = FlowMotion.hover) -> some View {
        modifier(FlowFeedback(value: value, animation: animation))
    }

    func flowReplacement<Value: Equatable>(_ value: Value, numeric: Bool = false) -> some View {
        modifier(FlowReplacement(value: value, numeric: numeric))
    }
}

private struct FlowFeedback<Value: Equatable>: ViewModifier {
    let value: Value
    let animation: Animation
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content.animation(reduced ? nil : animation, value: value)
    }
}

private struct FlowReplacement<Value: Equatable>: ViewModifier {
    let value: Value
    let numeric: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var transition: ContentTransition {
        if #available(macOS 14, *), numeric && !reduced { return .numericText() }
        return .opacity
    }

    func body(content: Content) -> some View {
        content.contentTransition(transition)
            .animation(reduced ? FlowMotion.reduced : FlowMotion.selection, value: value)
    }
}

/// A stable button label keeps keyboard focus and the pointer target during swaps.
struct FlowSymbol: View {
    let name: String
    init(_ name: String) { self.name = name }

    var body: some View {
        Image(systemName: name).flowReplacement(name)
    }
}

struct FlowClearSearch: View {
    @Binding var query: String
    let label: String

    var body: some View {
        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(FlowIconButtonStyle())
            .opacity(query.isEmpty ? 0 : 1)
            .disabled(query.isEmpty)
            .allowsHitTesting(!query.isEmpty)
            .accessibilityHidden(query.isEmpty)
            .flowFeedback(query.isEmpty)
            .accessibilityLabel(label)
            .help(label)
    }
}

struct FlowRowButtonStyle: ButtonStyle {
    var radius: CGFloat = 9
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(FlowControlFeedback(
            isPressed: configuration.isPressed, cornerRadius: radius,
            hoverFill: ClipFlowTheme(scheme: scheme).foreground.opacity(0.055), pressedScale: 1
        ))
    }
}

struct FlowControlFeedback: ViewModifier {
    let isPressed: Bool
    var cornerRadius: CGFloat = 8
    var hoverFill: Color?
    var pressedScale: CGFloat = 0.975
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        let pressed = isEnabled && isPressed
        let label = content
            .opacity(pressed ? 0.82 : 1)
            .scaleEffect(pressed && !reduceMotion ? pressedScale : 1)
            .animation(reduceMotion ? nil : (pressed ? FlowMotion.press : FlowMotion.release), value: pressed)
            .contentShape(Rectangle())
        if let hoverFill {
            label
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(hoverFill)
                        .opacity(hovering && isEnabled ? 1 : 0)
                        .flowFeedback(hovering)
                }
                .onHover { hovering = $0 }
        } else {
            label
        }
    }
}
