import SwiftUI

struct HoverButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(ControlFeedback(cornerRadius: cornerRadius, pressed: configuration.isPressed))
            .opacity(enabled ? 1 : 0.55)
    }
}

struct ControlFeedback: ViewModifier {
    var cornerRadius: CGFloat = 6
    var pressed = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func body(content: Content) -> some View {
        let pressedOpacity: Double = contrast == .increased
            ? (colorScheme == .dark ? 0.22 : 0.16)
            : (colorScheme == .dark ? 0.12 : 0.09)
        let hoverOpacity: Double = contrast == .increased
            ? (colorScheme == .dark ? 0.13 : 0.09)
            : (colorScheme == .dark ? 0.065 : 0.045)
        content
            .background {
                if enabled && (pressed || hovering) {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(pressed ? pressedOpacity : hoverOpacity))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
