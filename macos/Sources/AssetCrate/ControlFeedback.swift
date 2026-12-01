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
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                if enabled && (pressed || hovering) {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.primary.opacity(pressed ? 0.18 : (colorScheme == .dark ? 0.13 : 0.08)))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
