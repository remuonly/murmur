import AppKit
import SwiftUI

/// Murmur's Optical Acoustic Lens design tokens for macOS 26+ Liquid Glass.
enum MurmurSpace {
  static let xs: CGFloat = 4
  static let sm: CGFloat = 8
  static let md: CGFloat = 12
  static let lg: CGFloat = 16
  static let xl: CGFloat = 24
}

enum MurmurRadius {
  /// Continuous corner radius for multi-line / expanded HUD capsule (smoothly matches 40pt pill curvature).
  static let capsuleMultiLine: CGFloat = 22
  /// Concentric inner radius for MenuBarPopover recessed draft surface (outer ~28pt - 14pt padding = 14pt).
  static let popoverCard: CGFloat = 14
  /// Sculpted Magic Keyboard physical `fn` keycap radius (`76 × 76pt`).
  static let keycap: CGFloat = 18
  /// Settings acoustic stage & mode card radius.
  static let stage: CGFloat = 16
  static let modeCard: CGFloat = 14
}

enum MurmurColor {
  /// Cool optical blue-to-moon-indigo prism gradient — reserved strictly for Smart voice bars & micro-glyphs.
  static func smartGradient(for scheme: ColorScheme) -> LinearGradient {
    let colors: [Color] =
      scheme == .dark
      ? [
        Color(red: 0.455, green: 0.682, blue: 1.0),
        Color(red: 0.659, green: 0.643, blue: 1.0),
      ]
      : [
        Color(red: 0.169, green: 0.384, blue: 1.0),
        Color(red: 0.369, green: 0.361, blue: 0.902),
      ]
    return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
  }

  static func smartAccent(for scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.56, green: 0.66, blue: 1.0)
      : Color(red: 0.25, green: 0.37, blue: 0.96)
  }

  /// Borderless, shadowless ultra-light recessed surface for content inside native Liquid Glass popovers.
  static func recessedSurface(for scheme: ColorScheme) -> Color {
    scheme == .dark ? Color.white.opacity(0.065) : Color.primary.opacity(0.048)
  }

  /// Deep optical acoustic chamber for the Settings live 24-bar mic oscilloscope.
  static func acousticChamber(for scheme: ColorScheme) -> Color {
    scheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.048)
  }

  /// Sculpted physical Magic Keyboard keycap surface gradient.
  static func keycapGradient(for scheme: ColorScheme) -> LinearGradient {
    if scheme == .dark {
      return LinearGradient(
        colors: [
          Color(red: 0.22, green: 0.225, blue: 0.245),
          Color(red: 0.155, green: 0.16, blue: 0.175),
        ],
        startPoint: .top,
        endPoint: .bottom
      )
    } else {
      return LinearGradient(
        colors: [
          Color(red: 1.0, green: 1.0, blue: 1.0),
          Color(red: 0.945, green: 0.948, blue: 0.962),
        ],
        startPoint: .top,
        endPoint: .bottom
      )
    }
  }
}

extension View {
  /// Ensures macOS Full Keyboard Access (`Tab`) draws a crisp native focus ring matching the control's silhouette
  /// without adding visual chrome during pointer clicks.
  func keyboardFocusShape<S: Shape>(_ shape: S) -> some View {
    self
      .contentShape(shape)
      .contentShape(.focusEffect, shape)
      .focusEffectDisabled(false)
  }
}
