import SwiftUI
import QuotaCore

/// Liquid Glass on macOS 26 / iOS 26, translucent material before that. One place to keep the look consistent.
/// With Reduce Transparency on, an opaque grouped background instead.
public struct GlassCard: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(opaqueCardBackground, in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.12)))
        } else if #available(macOS 26.0, iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.08)))
        }
    }
}

private var opaqueCardBackground: Color {
    #if os(macOS)
    Color(nsColor: .controlBackgroundColor)
    #else
    Color(uiColor: .secondarySystemGroupedBackground)
    #endif
}

/// A colour with separate light/dark variants: bright on dark glass, deeper on light backgrounds so
/// coloured text stays readable over a white desktop.
public func adaptiveColor(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
    #if os(macOS)
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let c = isDark ? dark : light
        return NSColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
    })
    #else
    Color(uiColor: UIColor { traits in
        let c = traits.userInterfaceStyle == .dark ? dark : light
        return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
    })
    #endif
}

/// Usage colour by level, shared by bars, labels and charts.
public func usageTint(_ percent: Double) -> Color {
    switch UsageLevel(percent) {
    case .ok: adaptiveColor(light: (0.12, 0.55, 0.30), dark: (0.30, 0.78, 0.47))
    case .warning: adaptiveColor(light: (0.72, 0.45, 0.00), dark: (0.98, 0.75, 0.25))
    case .critical: adaptiveColor(light: (0.80, 0.16, 0.16), dark: (0.96, 0.36, 0.34))
    }
}

/// Colour for a limit's risk (bar, percentage, headline): fits green, tight orange, runs out / reached red.
/// Pair with `UsageForecast.Risk(usedPercent:forecast:)`, which falls back to the usage level without a forecast.
public func riskTint(_ risk: UsageForecast.Risk) -> Color { usageTint(riskTintPercent(risk)) }

/// `riskTint` as a percentage for `GlowBar(tintPercent:)`.
public func riskTintPercent(_ risk: UsageForecast.Risk) -> Double {
    switch risk {
    case .safe: 0
    case .watch: 60
    case .atRisk, .exhausted: 100
    }
}

/// Warning text (and warning fill) for a role in a theme: `WarningPalette`, checked ≥ 4.5:1 on every card and popover
/// surface, ≥ 7:1 with Increase Contrast. Observatory's cards are dark in both appearances, so it always takes the
/// dark variant.
public func warningColor(_ role: WarningPalette.Role, theme: AppTheme, increasedContrast: Bool = false) -> Color {
    paletteColor(WarningPalette.text(role, increasedContrast: increasedContrast), theme: theme)
}

/// A `WarningPalette` variant in a theme: Observatory's surfaces are dark in both appearances, so it takes the dark one.
public func paletteColor(_ variant: WarningPalette.Variant, theme: AppTheme) -> Color {
    let light = WarningPalette.components(variant.light), dark = WarningPalette.components(variant.dark)
    return theme == .observatory ? adaptiveColor(light: dark, dark: dark) : adaptiveColor(light: light, dark: dark)
}

/// Risk-coloured text, colour only (no backdrop). Watch and red come from `WarningPalette`; green uses a deeper (light)
/// or paler (dark) shade than the bars: ≥ 4.5:1 on the grey popover glass (#e5e5ea light, #3a3a3c–#48484a dark).
struct RiskTextStyle: ViewModifier {
    let risk: UsageForecast.Risk
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        switch risk {
        case .watch: content.foregroundStyle(warningColor(.watch, theme: theme, increasedContrast: contrast == .increased))
        case .atRisk, .exhausted: content.foregroundStyle(warningColor(.danger, theme: theme, increasedContrast: contrast == .increased))
        case .safe:
            if theme == .goodLimits {
                content.foregroundStyle(GoodLimitsTheme.riskText(risk))
            } else {
                content.foregroundStyle(adaptiveColor(light: (0.08, 0.45, 0.24), dark: (0.36, 0.82, 0.52)))
            }
        }
    }
}

/// A bar fill in a `LimitPresentation.Tone`: risk drives the fill; neutral is ink, not a verdict.
func toneFill(_ tone: LimitPresentation.Tone, theme: AppTheme, increasedContrast: Bool) -> Color {
    switch tone {
    case .danger: warningColor(.danger, theme: theme, increasedContrast: increasedContrast)
    case .watch: warningColor(.watch, theme: theme, increasedContrast: increasedContrast)
    case .muted: Color.secondary.opacity(0.45)
    case .neutral: theme == .goodLimits ? GoodLimitsTheme.usageFill(0) : Color.primary.opacity(0.55)
    }
}

/// Text in a `LimitPresentation.Tone`: warnings from `WarningPalette`, neutral in primary ink, muted secondary.
struct LimitToneStyle: ViewModifier {
    let tone: LimitPresentation.Tone
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        switch tone {
        case .danger: content.foregroundStyle(warningColor(.danger, theme: theme, increasedContrast: contrast == .increased))
        case .watch: content.foregroundStyle(warningColor(.watch, theme: theme, increasedContrast: contrast == .increased))
        case .neutral: content.foregroundStyle(.primary)
        case .muted: content.foregroundStyle(.secondary)
        }
    }
}

public extension View {
    func riskTextStyle(_ risk: UsageForecast.Risk) -> some View { modifier(RiskTextStyle(risk: risk)) }
    func limitToneStyle(_ tone: LimitPresentation.Tone) -> some View { modifier(LimitToneStyle(tone: tone)) }
}

/// Rounded, glowing progress bar used everywhere a window or credit line is drawn.
public struct GlowBar: View {
    let percent: Double
    let height: CGFloat
    let marker: Double?
    let tintPercent: Double?
    /// An explicit fill (the redesign's risk tone) instead of the usage-level tint.
    let fill: Color?
    @Environment(\.appTheme) private var theme
    public init(percent: Double, height: CGFloat = 7, marker: Double? = nil, tintPercent: Double? = nil, fill: Color? = nil) {
        self.percent = percent; self.height = height; self.marker = marker; self.tintPercent = tintPercent; self.fill = fill
    }

    public var body: some View {
        if theme == .goodLimits {
            GoodLimitsBar(percent: percent, height: height, marker: marker, tintPercent: tintPercent, fill: fill)
        } else {
            standardBody
        }
    }

    @ViewBuilder private var standardBody: some View {
        let tint = fill ?? usageTint(tintPercent ?? percent)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.08))
                // Exactly zero is an empty track; anything above keeps a visible nub so 0.4 % is not "nothing".
                if percent > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(height, geo.size.width * min(1, percent / 100)))
                        .shadow(color: tint.opacity(0.22), radius: 2, y: 1)
                }
            }
        }
        .frame(height: height)
        // The pace marker sits on top of the track without changing its height: a tick across the bar and a
        // small triangle in the 6 pt reserved above it. Without a marker the bar is exactly `height` tall.
        .overlay {
            if let marker {
                GeometryReader { geo in
                    let x = geo.size.width * min(1, max(0, marker / 100))
                    // Two-tone, as in GoodLimits.ai: an outline of the opposite colour keeps the tick visible on the
                    // empty track and on any fill, a pale warning fill in dark mode included (§3.2).
                    Capsule()
                        .fill(GoodLimitsTheme.markerOutline)
                        .frame(width: 3.5, height: height + 4)
                        .position(x: x, y: height / 2)
                    Capsule()
                        .fill(GoodLimitsTheme.markerCore)
                        .frame(width: 1.5, height: height + 2)
                        .position(x: x, y: height / 2)
                    PaceTriangle()
                        .fill(.primary.opacity(0.85))
                        .frame(width: 7, height: 5)
                        .position(x: min(max(x, 3.5), max(3.5, geo.size.width - 3.5)), y: -3.5)
                }
            }
        }
        .padding(.top, marker == nil ? 0 : 6)
        .accessibilityHidden(true)
    }

    private struct PaceTriangle: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.closeSubpath()
            return path
        }
    }
}
