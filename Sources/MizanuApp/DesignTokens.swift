import AppKit
import SwiftUI

enum MizanuTokens {
    // Spacing scale (4pt base)
    static let spaceXS: CGFloat = 4
    static let spaceSM: CGFloat = 8
    static let spaceMD: CGFloat = 12
    static let spaceLG: CGFloat = 16

    // Concentric radii
    static let cardRadius: CGFloat = 10
    static let hudOuterRadius: CGFloat = 16
    static let hudInnerRadius: CGFloat = 8
    static let iconRadius: CGFloat = 7
    static let smallIconRadius: CGFloat = 5

    // Semantic colors (adaptive in macOS Light & Dark Mode)
    static let writeAccent: Color = .orange
    static let deletionAccent: Color = .teal
    static let criticalAccent: Color = .red
}

/// Tactile macOS icon button with expanded hit target, hover pill, press scale (0.96), and reduced-motion support.
struct TactileIconButtonStyle: ButtonStyle {
    var size: CGFloat = 26
    var cornerRadius: CGFloat = 6
    var tint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        TactileIconButtonBody(
            configuration: configuration,
            size: size,
            cornerRadius: cornerRadius,
            tint: tint
        )
    }

    private struct TactileIconButtonBody: View {
        let configuration: Configuration
        let size: CGFloat
        let cornerRadius: CGFloat
        let tint: Color?

        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundFill)
                )
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { hovering in
                    isHovered = hovering
                }
        }

        private var backgroundFill: Color {
            let base = tint ?? Color.primary
            if configuration.isPressed {
                return base.opacity(0.18)
            }
            if isHovered {
                return base.opacity(0.11)
            }
            return .clear
        }
    }
}

/// Tactile pill/text action button with hover highlight and 0.96 press scale.
struct TactilePillButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 3
    var baseOpacity: Double = 0.08

    func makeBody(configuration: Configuration) -> some View {
        TactilePillButtonBody(
            configuration: configuration,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            baseOpacity: baseOpacity
        )
    }

    private struct TactilePillButtonBody: View {
        let configuration: Configuration
        let horizontalPadding: CGFloat
        let verticalPadding: CGFloat
        let baseOpacity: Double

        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(
                            configuration.isPressed ? min(0.22, baseOpacity + 0.12)
                                : (isHovered ? min(0.16, baseOpacity + 0.06) : baseOpacity)
                        ))
                )
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
                .contentShape(Capsule())
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

/// Subtle 0.5pt inset outline around app icons so light and dark icons maintain crisp edges on any material.
struct SubtleIconOutline: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
    }
}

extension View {
    func subtleIconOutline(cornerRadius: CGFloat = MizanuTokens.iconRadius) -> some View {
        modifier(SubtleIconOutline(cornerRadius: cornerRadius))
    }
}
