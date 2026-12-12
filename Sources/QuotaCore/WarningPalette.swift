import Foundation

/// Warning text colours shared by every theme (Docs/redesign-astra-6.3.md §3.7), as sRGB hex so the contrast can be
/// checked without a renderer. Text at full opacity, never on a red pill. The same colours fill warning bars, which
/// only need 3:1. QuotaUI turns them into SwiftUI colours (`warningColor`).
///
/// Targets: ≥ 4.5:1 on every surface below, ≥ 7:1 with Increase Contrast. Light danger is the proposal's #B42318; dark
/// danger is a shade paler than its #FF9B96, which is only 4.51:1 on the darkest popover glass.
public enum WarningPalette {
    public enum Role: CaseIterable, Sendable { case danger, watch }

    public struct Variant: Sendable, Hashable {
        public var light: UInt32
        public var dark: UInt32
    }

    public static func text(_ role: Role, increasedContrast: Bool = false) -> Variant {
        switch (role, increasedContrast) {
        case (.danger, false): Variant(light: 0xB42318, dark: 0xFFA8A3)
        case (.watch, false): Variant(light: 0x804000, dark: 0xFFCA80)
        case (.danger, true): Variant(light: 0x8A1A10, dark: 0xFFD9D6)
        case (.watch, true): Variant(light: 0x5C2E00, dark: 0xFFE6B8)
        }
    }

    /// Card ink for everything but warnings: titles and percentages (primary), metadata and muted values (secondary).
    /// The system's secondary label is a translucent grey that falls under 4.5:1 on the popover glass, so a card sets
    /// these as its two foreground levels. Checked like the warning text, on the same surfaces.
    public static let primaryText = Variant(light: 0x1D1D1F, dark: 0xF5F5F7)
    public static let secondaryText = Variant(light: 0x595960, dark: 0xC2C2CA)

    /// The surfaces must be the real composites under the text: a card that tints its background would leave them, so
    /// `LimitCard` separates cards with a hairline instead.
    /// Light surfaces warning text sits on: white, GoodLimits.ai card and track, the light popover glass composite, and
    /// the dashboard window's untinted glass card composite (its Limits section never takes the accent wash).
    public static let lightSurfaces: [UInt32] = [0xFFFFFF, 0xF2F2F2, 0xE6E6E7, 0xE5E5EA, 0xECECEC]
    /// Dark surfaces: GoodLimits.ai background and card, the dark popover glass composites, Observatory's cards and
    /// panel, which are dark in both appearances (so Observatory always takes the dark variant and draws its content
    /// in the dark scheme), the dashboard window's untinted glass card and its Reduce Transparency card, and a dark
    /// widget's background (widgets keep the system look in Observatory).
    public static let darkSurfaces: [UInt32] = [0x09090C, 0x222224, 0x3A3A3C, 0x48484A, 0x383852, 0x24263D, 0x323232, 0x1E1E1E,
                                                0x1F2133, 0x141726, 0x1C1C1E]

    /// WCAG contrast `(lighter + 0.05) / (darker + 0.05)` of two sRGB colours.
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((hex >> shift) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// (r, g, b) in 0...1.
    public static func components(_ hex: UInt32) -> (Double, Double, Double) {
        (Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }
}
