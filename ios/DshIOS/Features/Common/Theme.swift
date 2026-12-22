// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Semantic design tokens for the DSH iOS client.
//
// Everything here is Dynamic-Type safe: type is expressed with *text styles*
// (`.body`, `.caption`, …) so it scales with the user's setting, and colours are
// either system semantic colours or `UIColor(dynamicProvider:)` pairs, so light
// and dark are both correct without a second palette.
//
// No third-party dependencies; UIKit is imported only for the dynamic colour
// providers (there is no SwiftUI-only API for that on iOS 16).

import SwiftUI
import UIKit

// MARK: - Appearance

/// The user's appearance choice, persisted with `@AppStorage`.
enum AppearanceMode: String, CaseIterable, Identifiable, Equatable {
    case system
    case light
    case dark

    /// `@AppStorage` key shared by the app root and the settings screen.
    static let storageKey = "appearance.mode"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    /// `nil` means "let the system decide", which is what `.preferredColorScheme` wants.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - Metrics

enum DshMetrics {
    /// Minimum tappable square, per HIG. Rows never go below this.
    static let hitTarget: CGFloat = 44
    /// Comfortable reading measure for prose.
    static let readableWidth: CGFloat = 720
    /// A status dot.
    static let dot: CGFloat = 8
    /// Hairline.
    static let hairline: CGFloat = 1 / 3
}

enum DshSpacing {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

enum DshRadius {
    static let s: CGFloat = 6
    static let m: CGFloat = 10
    static let l: CGFloat = 14
    static let xl: CGFloat = 20
    static let pill: CGFloat = 999
}

// MARK: - Type scale

/// Fonts are built from text styles, never from fixed point sizes, so Dynamic
/// Type keeps working. Monospace uses the same styles with `design: .monospaced`.
enum DshFont {
    static var largeTitle: Font { .system(.largeTitle, design: .default, weight: .bold) }
    static var title: Font { .system(.title, design: .default, weight: .semibold) }
    static var title2: Font { .system(.title2, design: .default, weight: .semibold) }
    static var title3: Font { .system(.title3, design: .default, weight: .semibold) }
    static var headline: Font { .system(.headline) }
    static var body: Font { .system(.body) }
    static var bodyEmphasized: Font { .system(.body, weight: .semibold) }
    static var callout: Font { .system(.callout) }
    static var subheadline: Font { .system(.subheadline) }
    static var subheadlineEmphasized: Font { .system(.subheadline, weight: .semibold) }
    static var footnote: Font { .system(.footnote) }
    static var caption: Font { .system(.caption) }
    static var caption2: Font { .system(.caption2) }

    static var mono: Font { .system(.body, design: .monospaced) }
    static var monoCallout: Font { .system(.callout, design: .monospaced) }
    static var monoFootnote: Font { .system(.footnote, design: .monospaced) }
    static var monoCaption: Font { .system(.caption, design: .monospaced) }
    static var monoCaption2: Font { .system(.caption2, design: .monospaced) }
}

// MARK: - Colours

extension Color {
    /// A colour that resolves differently in light and dark.
    static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }
}

/// Semantic palette. Names describe *role*, not hue, so a future theme change
/// only touches this enum.
enum DshColor {
    // Surfaces
    static var canvas: Color { Color(uiColor: .systemBackground) }
    static var groupedCanvas: Color { Color(uiColor: .secondarySystemBackground) }
    static var elevated: Color { Color(uiColor: .tertiarySystemBackground) }
    static var card: Color { Color(uiColor: .secondarySystemBackground) }
    static var well: Color { Color(uiColor: .tertiarySystemFill) }
    static var separator: Color { Color(uiColor: .separator) }
    static var hairline: Color { Color(uiColor: .separator).opacity(0.5) }

    // Text
    static var text: Color { Color(uiColor: .label) }
    static var textSecondary: Color { Color(uiColor: .secondaryLabel) }
    static var textTertiary: Color { Color(uiColor: .tertiaryLabel) }
    static var textPlaceholder: Color { Color(uiColor: .placeholderText) }

    // Accents
    static var accent: Color { .accentColor }
    static var warning: Color { Color(uiColor: .systemOrange) }
    static var danger: Color { Color(uiColor: .systemRed) }
    static var success: Color { Color(uiColor: .systemGreen) }
    static var info: Color { Color(uiColor: .systemBlue) }
    static var neutral: Color { Color(uiColor: .systemGray) }

    // Attention surfaces (approval / question cards)
    static var attentionBackground: Color {
        .dynamic(
            light: UIColor.systemOrange.withAlphaComponent(0.10),
            dark: UIColor.systemOrange.withAlphaComponent(0.18)
        )
    }
    static var attentionBorder: Color {
        .dynamic(
            light: UIColor.systemOrange.withAlphaComponent(0.45),
            dark: UIColor.systemOrange.withAlphaComponent(0.55)
        )
    }
    static var askBackground: Color {
        .dynamic(
            light: UIColor.systemBlue.withAlphaComponent(0.09),
            dark: UIColor.systemBlue.withAlphaComponent(0.16)
        )
    }
    static var askBorder: Color {
        .dynamic(
            light: UIColor.systemBlue.withAlphaComponent(0.40),
            dark: UIColor.systemBlue.withAlphaComponent(0.50)
        )
    }
    static var dangerBackground: Color {
        .dynamic(
            light: UIColor.systemRed.withAlphaComponent(0.09),
            dark: UIColor.systemRed.withAlphaComponent(0.16)
        )
    }
    static var dangerBorder: Color {
        .dynamic(
            light: UIColor.systemRed.withAlphaComponent(0.40),
            dark: UIColor.systemRed.withAlphaComponent(0.50)
        )
    }

    // Code wells
    static var codeBackground: Color {
        .dynamic(light: UIColor.systemGray6, dark: UIColor(white: 0.11, alpha: 1))
    }
    static var codeBorder: Color {
        .dynamic(
            light: UIColor.black.withAlphaComponent(0.10),
            dark: UIColor.white.withAlphaComponent(0.12)
        )
    }
    static var codeText: Color { Color(uiColor: .label) }

    // User bubbles
    static var bubbleBackground: Color {
        .dynamic(light: UIColor.systemBlue.withAlphaComponent(0.12), dark: UIColor.systemBlue.withAlphaComponent(0.24))
    }
    static var bubbleBorder: Color {
        .dynamic(
            light: UIColor.systemBlue.withAlphaComponent(0.25),
            dark: UIColor.systemBlue.withAlphaComponent(0.35)
        )
    }

    // Status
    static var online: Color { Color(uiColor: .systemGreen) }
    static var offline: Color { Color(uiColor: .systemGray3) }
    static var busy: Color { Color(uiColor: .systemOrange) }

    static var selection: Color { .accentColor }
}

// MARK: - Reusable surface styles

/// A rounded container used for cards, wells and rows.
struct DshSurfaceStyle {
    var fill: Color = DshColor.card
    var border: Color? = DshColor.hairline
    var radius: CGFloat = DshRadius.l
    var padding: EdgeInsets = EdgeInsets(
        top: DshSpacing.m,
        leading: DshSpacing.l,
        bottom: DshSpacing.m,
        trailing: DshSpacing.l
    )
}

struct DshSurfaceModifier: ViewModifier {
    let style: DshSurfaceStyle

    func body(content: Content) -> some View {
        content
            .padding(style.padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style.fill)
            .clipShape(RoundedRectangle(cornerRadius: style.radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: style.radius, style: .continuous)
                    .strokeBorder(style.border ?? .clear, lineWidth: 1)
            )
    }
}

extension View {
    func dshSurface(_ style: DshSurfaceStyle = DshSurfaceStyle()) -> some View {
        modifier(DshSurfaceModifier(style: style))
    }

    /// Applies the user's appearance choice to a subtree.
    func dshAppearance(_ mode: AppearanceMode) -> some View {
        preferredColorScheme(mode.colorScheme)
    }
}

// MARK: - Motion

/// Durations kept in one place; all are short enough to respect Reduce Motion
/// when we animate (see `DshMotion.duration(reduceMotion:)`).
enum DshMotion {
    static let quick: Double = 0.16
    static let standard: Double = 0.24
    static let slow: Double = 0.38

    static func duration(_ base: Double, reduceMotion: Bool) -> Double {
        reduceMotion ? 0 : base
    }
}

// MARK: - Tones

/// The four visual voices a card can speak in.
enum DshTone {
    case neutral
    case attention
    case ask
    case danger

    var fill: Color {
        switch self {
        case .neutral: return DshColor.card
        case .attention: return DshColor.attentionBackground
        case .ask: return DshColor.askBackground
        case .danger: return DshColor.dangerBackground
        }
    }

    var border: Color {
        switch self {
        case .neutral: return DshColor.hairline
        case .attention: return DshColor.attentionBorder
        case .ask: return DshColor.askBorder
        case .danger: return DshColor.dangerBorder
        }
    }

    var accent: Color {
        switch self {
        case .neutral: return DshColor.textSecondary
        case .attention: return DshColor.warning
        case .ask: return DshColor.info
        case .danger: return DshColor.danger
        }
    }

    var symbol: String {
        switch self {
        case .neutral: return "info.circle"
        case .attention: return "exclamationmark.shield"
        case .ask: return "questionmark.bubble"
        case .danger: return "exclamationmark.triangle"
        }
    }
}
