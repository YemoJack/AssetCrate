import AppKit
import SwiftUI

enum DesignTokens {
    enum Typography {
        static let brandTitle = Font.system(size: 15, weight: .semibold)
        static let inspectorTitle = Font.system(size: 15, weight: .semibold)
        static let body = Font.body
        static let bodyMedium = Font.body.weight(.medium)
        static let bodySemibold = Font.body.weight(.semibold)
        static let callout = Font.callout
        static let calloutMedium = Font.callout.weight(.medium)
        static let calloutSemibold = Font.callout.weight(.semibold)
        static let subheadline = Font.subheadline
        static let subheadlineMedium = Font.subheadline.weight(.medium)
        static let sidebarSectionHeader = Font.subheadline.weight(.semibold)
        static let sidebarCount = Font.system(size: 11, design: .rounded).monospacedDigit()
        static let caption = Font.caption
        static let captionMedium = Font.caption.weight(.medium)
        static let captionMonospaced = Font.system(.caption, design: .monospaced)
        static let compactIcon = Font.system(size: 10, weight: .semibold)
    }

    enum Metrics {
        static let controlCornerRadius: CGFloat = 8
        static let compactCornerRadius: CGFloat = 6
        static let cardCornerRadius: CGFloat = 12
        static let sidebarHeaderButtonSize: CGFloat = 24
        static let sidebarDisclosureWidth: CGFloat = 22
        static let sidebarRowHeight: CGFloat = 30
    }

    static func surfaceFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color(nsColor: .controlBackgroundColor)
        }
        return colorScheme == .dark ? Color.white.opacity(0.055) : Color(nsColor: .controlBackgroundColor)
    }

    static func inspectorBackground(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if colorScheme == .dark {
            return Color(nsColor: .underPageBackgroundColor)
        }
        return Color(nsColor: .windowBackgroundColor)
    }

    static func previewStageFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return colorScheme == .dark ? Color(nsColor: .underPageBackgroundColor) : Color(nsColor: .controlBackgroundColor)
        }
        return colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.035)
    }

    static func chipFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055)
    }

    static func borderStroke(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.9 : 0.75)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08)
    }

    static func sidebarSelectedFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.18)
        }
        return colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    static func sidebarHoverFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.09)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.04)
    }

    static func floatingBarBackground(reduceTransparency: Bool) -> AnyShapeStyle {
        if reduceTransparency {
            return AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
        }
        return AnyShapeStyle(.regularMaterial)
    }

    static func filterBarBackground(reduceTransparency: Bool) -> AnyShapeStyle {
        if reduceTransparency {
            return AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
        }
        return AnyShapeStyle(.bar)
    }
}
