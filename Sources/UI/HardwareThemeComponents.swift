// HardwareThemeComponents.swift
// VibePAD V5 — A25X Hardware Typography (DIN + SF Mono), 5 Themes (incl. Black Studio UI-21 &
// Apple Liquid Glass UI-22), Gliding Tab Bar (UI-1), Spring Press Bounce (UI-2), Corner Reticles (UI-11),
// Precision Slider Ticks (UI-12) + Machined-Knob Detents (#48), 3 Signal LEDs (UI-14),
// Decluttered Single-Line Toggles (UI-15/17), and Draw 2.0 Drum Pad / Ripple Visualizers.

import AppKit
import CoreText
import SwiftUI

// MARK: - A25X Hardware Typography (Bundled SIL OFL Exo 2 + Saira Condensed + SF Mono)

private final class VibeFontRegistryState: @unchecked Sendable {
    static let shared = VibeFontRegistryState()
    private var lock = os_unfair_lock()
    private var didRegister = false

    func ensureRegistered(extraSearchDirectories: [URL] = []) {
        os_unfair_lock_lock(&lock)
        if didRegister && extraSearchDirectories.isEmpty {
            os_unfair_lock_unlock(&lock)
            return
        }
        didRegister = true
        os_unfair_lock_unlock(&lock)

        var candidateDirs: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidateDirs.append(res.appendingPathComponent("Fonts", isDirectory: true))
            candidateDirs.append(res)
        }
        candidateDirs.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Fonts", isDirectory: true))
        candidateDirs.append(contentsOf: extraSearchDirectories)

        let fontFiles = [
            "Exo2-Variable.ttf",
            "SairaCondensed-Medium.ttf",
            "SairaCondensed-SemiBold.ttf"
        ]

        let fm = FileManager.default
        for dir in candidateDirs {
            for file in fontFiles {
                let url = dir.appendingPathComponent(file)
                if fm.fileExists(atPath: url.path) {
                    _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                }
            }
        }
    }
}

enum VibeFonts {
    enum DisplayWeight {
        case regular
        case medium
        case semiBold
        case bold

        var postScriptName: String {
            switch self {
            case .regular:  return "Exo2-Regular"
            case .medium:   return "Exo2-Regular_Medium"
            case .semiBold: return "Exo2-Regular_SemiBold"
            case .bold:     return "Exo2-Regular_Bold"
            }
        }
    }

    enum HUDWeight {
        case medium
        case semiBold

        var postScriptName: String {
            switch self {
            case .medium:   return "SairaCondensed-Medium"
            case .semiBold: return "SairaCondensed-SemiBold"
            }
        }
    }

    static func registerBundledFonts(extraSearchDirectories: [URL] = []) {
        VibeFontRegistryState.shared.ensureRegistered(extraSearchDirectories: extraSearchDirectories)
    }

    /// Returns `(exo2Resolved, sairaCondensedResolved)` for automated runtime & unit-test font verification.
    static func verifyRegisteredFonts() -> (exo2: Bool, sairaCondensed: Bool) {
        registerBundledFonts()
        let exo = NSFont(name: DisplayWeight.medium.postScriptName, size: 16) != nil
            || NSFont(name: DisplayWeight.regular.postScriptName, size: 16) != nil
        let saira = NSFont(name: HUDWeight.semiBold.postScriptName, size: 12) != nil
            || NSFont(name: HUDWeight.medium.postScriptName, size: 12) != nil
        return (exo, saira)
    }

    /// Wide geometric smooth-curved sci-fi display font matching the `A25X` hardware reference (`Exo 2`).
    static func display(_ size: CGFloat, weight: DisplayWeight = .medium) -> Font {
        registerBundledFonts()
        return Font.custom(weight.postScriptName, size: size)
    }

    /// Condensed technical uppercase HUD font matching `SYNTHESIS PORT 83` (`Saira Condensed`).
    static func hud(_ size: CGFloat, weight: HUDWeight = .semiBold) -> Font {
        registerBundledFonts()
        return Font.custom(weight.postScriptName, size: size)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        Font.system(size: size, weight: weight, design: .monospaced)
    }

    static func body(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        Font.system(size: size, weight: weight)
    }
}

// MARK: - 5-Theme Dynamic Hardware Palette (UI-21 Black Studio & UI-22 Liquid Glass)

struct ThemePalette {
    let theme: AppTheme
    let isDark: Bool

    /// True ONLY for the dedicated A25X hardware theme (`Black Studio`).
    /// All standard themes (`Black & White`, `Clear Glass`, `System Accent`, `Liquid Glass`)
    /// preserve V4's crisp, grounded native Apple SF Pro / SF Mono typography and clean chrome.
    var isA25X: Bool { theme == .studioBlack }

    // MARK: Theme-Scoped Typography (V4 Native SF Pro/Mono on Standard Themes · Bundled Exo 2 + Saira Condensed ONLY on A25X)

    var brandTitleText: String { "VibePAD" }
    var brandTaglineText: String { isA25X ? "ACOUSTICS YOU CAN FEEL" : "acoustics you can feel" }
    var brandTitleTracking: CGFloat { isA25X ? 1.15 : 0.35 }
    var brandTaglineTracking: CGFloat { isA25X ? 1.35 : 0.0 }
    var sectionLabelTracking: CGFloat { isA25X ? 1.30 : 1.0 }

    func brandTitleFont() -> Font {
        isA25X ? VibeFonts.display(17.5, weight: .medium) : .system(size: 14.5, weight: .semibold)
    }

    func brandTaglineFont() -> Font {
        isA25X ? VibeFonts.hud(9.6, weight: .semiBold) : .system(size: 9.8, weight: .regular)
    }

    func sectionLabelFont(_ size: CGFloat = 9.0) -> Font {
        isA25X ? VibeFonts.hud(size + 1.0, weight: .semiBold) : VibeFonts.mono(size, weight: .semibold)
    }

    func numericReadoutFont(_ size: CGFloat = 10.6) -> Font {
        isA25X ? VibeFonts.display(size + 2.2, weight: .medium).monospacedDigit() : VibeFonts.mono(size, weight: .semibold)
    }

    func cardTitleFont(_ size: CGFloat = 12.2) -> Font {
        isA25X ? VibeFonts.display(size + 0.6, weight: .medium) : .system(size: size, weight: .semibold)
    }

    func hudSubtitleFont(_ size: CGFloat = 8.8) -> Font {
        isA25X ? VibeFonts.hud(size + 0.6, weight: .semiBold) : VibeFonts.mono(size - 0.6, weight: .semibold)
    }

    var textPrimary: Color {
        switch theme {
        case .blackWhite, .accent, .studioBlack:
            return .white
        case .clear:
            return isDark ? .white : Color(white: 0.05)
        case .liquidGlass:
            // Dynamic Ink Inversion: pure white ink on dark glass, deep obsidian ink on light glass
            return isDark ? .white : Color(white: 0.04)
        }
    }

    var textMuted: Color {
        switch theme {
        case .blackWhite, .accent:
            return Color(white: 0.64)
        case .studioBlack:
            return Color(white: 0.58)
        case .clear:
            return isDark ? Color.white.opacity(0.76) : Color.black.opacity(0.64)
        case .liquidGlass:
            return isDark ? Color.white.opacity(0.86) : Color.black.opacity(0.76)
        }
    }

    var textDim: Color {
        switch theme {
        case .blackWhite, .accent:
            return Color(white: 0.48)
        case .studioBlack:
            return Color(white: 0.42)
        case .clear:
            return isDark ? Color.white.opacity(0.58) : Color.black.opacity(0.52)
        case .liquidGlass:
            return isDark ? Color.white.opacity(0.70) : Color.black.opacity(0.60)
        }
    }

    var telemetryCyan: Color {
        switch theme {
        case .studioBlack:
            return Color(red: 0.17, green: 0.89, blue: 0.85) // A25X SYNTHESIS PORT cyan (#2CE2DA)
        case .liquidGlass:
            return isDark ? Color(red: 0.56, green: 0.95, blue: 1.0) : Color(red: 0.0, green: 0.34, blue: 0.68)
        case .accent:
            return Color.accentColor
        case .blackWhite, .clear:
            return textPrimary
        }
    }

    /// Smart Contrast micro-halo shadow: darkens behind white ink, brightens behind dark ink
    /// so Liquid Glass & Clear Glass labels stay legible over busy or high-contrast wallpapers.
    var glassTextShadow: Color {
        guard theme == .liquidGlass || theme == .clear else { return .clear }
        return isDark ? Color.black.opacity(0.62) : Color.white.opacity(0.78)
    }

    var surface: Color {
        switch theme {
        case .blackWhite:  return Color(white: 0.08)
        case .accent:      return Color(white: 0.09)
        case .studioBlack: return Color(red: 0.052, green: 0.052, blue: 0.060) // #0D0D0F anodized matte card
        case .clear:       return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
        case .liquidGlass: return isDark ? Color.white.opacity(0.08) : Color.white.opacity(0.32)
        }
    }

    var surfaceHi: Color {
        switch theme {
        case .blackWhite:  return Color(white: 0.14)
        case .accent:      return Color(white: 0.15)
        case .studioBlack: return Color(red: 0.095, green: 0.095, blue: 0.110)
        case .clear:       return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
        case .liquidGlass: return isDark ? Color.white.opacity(0.15) : Color.white.opacity(0.48)
        }
    }

    var border: Color {
        switch theme {
        case .blackWhite, .accent:
            return Color(white: 0.18)
        case .studioBlack:
            return Color.white.opacity(0.09) // Crisp 1 px white @ 9% hairline
        case .clear:
            return isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
        case .liquidGlass:
            return isDark ? Color.white.opacity(0.28) : Color.white.opacity(0.55)
        }
    }

    var borderHi: Color {
        switch theme {
        case .blackWhite, .accent:
            return Color(white: 0.30)
        case .studioBlack:
            return Color.white.opacity(0.20)
        case .clear:
            return isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.22)
        case .liquidGlass:
            return isDark ? Color.white.opacity(0.55) : Color.black.opacity(0.24)
        }
    }

    var activeFill: Color {
        switch theme {
        case .blackWhite:  return .white
        case .studioBlack: return Color(red: 1.0, green: 0.305, blue: 0.165) // A25X Signal Orange-Red (#FF4E2A)
        case .clear:       return isDark ? Color.white.opacity(0.92) : Color(white: 0.12)
        case .accent:      return Color.accentColor
        case .liquidGlass: return Color.accentColor
        }
    }

    var activeInk: Color {
        switch theme {
        case .blackWhite:  return .black
        case .studioBlack: return .white
        case .clear:       return isDark ? .black : .white
        case .accent:      return Self.contrastingAccentInk()
        case .liquidGlass: return Self.contrastingAccentInk()
        }
    }

    var inactiveKnob: Color {
        switch theme {
        case .blackWhite, .accent: return Color(white: 0.56)
        case .studioBlack:         return Color(white: 0.48)
        case .clear:               return isDark ? Color.white.opacity(0.65) : Color.black.opacity(0.48)
        case .liquidGlass:         return isDark ? Color.white.opacity(0.75) : Color.black.opacity(0.46)
        }
    }

    /// Asymmetric directional prismatic specular gradient for Liquid Glass surfaces (UI-22).
    var liquidGlassRimGradient: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(isDark ? 0.72 : 0.88), location: 0.0),
                .init(color: Color.white.opacity(isDark ? 0.10 : 0.20), location: 0.48),
                .init(color: Color.white.opacity(isDark ? 0.48 : 0.70), location: 1.0)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// WCAG 2.1 linearized relative-luminance ink inversion for any macOS System Accent color
    /// (ensures crisp black ink on bright accents like Yellow/Orange/Mint and white ink on dark accents).
    private static func contrastingAccentInk() -> Color {
        guard let rgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return .white }
        func linearize(_ c: CGFloat) -> CGFloat {
            c <= 0.03928 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        let lum = 0.2126 * linearize(rgb.redComponent)
            + 0.7152 * linearize(rgb.greenComponent)
            + 0.0722 * linearize(rgb.blueComponent)
        return lum > 0.36 ? .black : .white
    }
}

// MARK: - UI-2 Hover & Tactile Spring Press Bounce ButtonStyle

struct TactileSpringButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.968 : 1.0)
            .animation(.spring(response: 0.20, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

// MARK: - Liquid Glass Container & Optical Surface Modifiers (Apple HIG Native Single-Pass .regular)
//
// Apple macOS 26+ HIG Implementation:
//   - NSPopoverFrame's native NSGlassEffectView runs at Apple's balanced `.regular` Liquid Glass
//     style (authentic lensing, specular outer rim, and optimal legibility — never over-transparent
//     `.clear` and never double-blurred glass-on-glass).
//   - Sub-cards and pills render clean, flat translucent Apple Control Center surfaces inside the
//     popover with zero stacked `.glassEffect` layers.

struct LiquidGlassContainerWrapper<Content: View>: View {
    let isLiquidGlass: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

struct HardwareCardSurface: ViewModifier {
    let palette: ThemePalette
    let cornerRadius: CGFloat
    var borderHighlight: Bool = false

    func body(content: Content) -> some View {
        if palette.theme == .liquidGlass {
            content
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(
                                borderHighlight
                                    ? palette.activeFill.opacity(palette.isDark ? 0.14 : 0.12)
                                    : Color.white.opacity(palette.isDark ? 0.055 : 0.14)
                            )
                        // Subtle top-edge optical specular catchlight (clear center -> full desktop pass-through)
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: Color.white.opacity(palette.isDark ? 0.15 : 0.34), location: 0.0),
                                        .init(color: Color.white.opacity(palette.isDark ? 0.02 : 0.05), location: 0.32),
                                        .init(color: Color.clear, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(palette.liquidGlassRimGradient, lineWidth: borderHighlight ? 1.05 : 0.8)
                        .allowsHitTesting(false)
                )
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .shadow(color: Color.black.opacity(palette.isDark ? 0.22 : 0.08), radius: 4, y: 1.5)
        } else {
            content
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(palette.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(borderHighlight ? palette.borderHi : palette.border, lineWidth: 0.95)
                )
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

struct LiquidGlassCapsulePill: ViewModifier {
    let palette: ThemePalette
    let selected: Bool
    var glowPulse: Double = 0
    var interactive: Bool = true

    func body(content: Content) -> some View {
        if palette.theme == .liquidGlass {
            content
                .background(
                    ZStack {
                        Capsule()
                            .fill(
                                selected
                                    ? palette.activeFill.opacity(0.84)
                                    : Color.white.opacity(palette.isDark ? 0.075 : 0.18)
                            )
                        // Directional optical lens sheen on top edge
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(selected ? 0.28 : (palette.isDark ? 0.16 : 0.34)),
                                        Color.clear
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            selected
                                ? AnyShapeStyle(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.75), palette.activeFill.opacity(0.85)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                : AnyShapeStyle(palette.liquidGlassRimGradient),
                            lineWidth: selected ? (0.95 + CGFloat(glowPulse) * 0.85) : 0.75
                        )
                        .allowsHitTesting(false)
                )
                .shadow(
                    color: selected ? palette.activeFill.opacity(0.24 + glowPulse * 0.40) : Color.black.opacity(palette.isDark ? 0.16 : 0.05),
                    radius: selected ? (3.5 + CGFloat(glowPulse) * 5) : 2,
                    y: selected ? 0 : 1
                )
        } else {
            content
                .background(Capsule().fill(selected ? palette.activeFill : palette.surface))
                .overlay(
                    Capsule().strokeBorder(
                        selected
                            ? palette.activeFill.opacity(0.85 + glowPulse * 0.15)
                            : palette.border,
                        lineWidth: selected ? (1.0 + CGFloat(glowPulse) * 0.9) : 0.9
                    )
                )
                .shadow(
                    color: selected ? palette.activeFill.opacity(0.18 + glowPulse * 0.42) : .clear,
                    radius: 3 + CGFloat(glowPulse) * 5
                )
        }
    }
}

extension View {
    func hardwareCard(palette: ThemePalette, cornerRadius: CGFloat = 10, highlight: Bool = false) -> some View {
        modifier(HardwareCardSurface(palette: palette, cornerRadius: cornerRadius, borderHighlight: highlight))
    }

    func themedCapsulePill(palette: ThemePalette, selected: Bool, glowPulse: Double = 0, interactive: Bool = true) -> some View {
        modifier(LiquidGlassCapsulePill(palette: palette, selected: selected, glowPulse: glowPulse, interactive: interactive))
    }
}

// MARK: - UI-11 Subtle 1 px A25X Corner Reticle Brackets

struct CornerReticlesOverlay: View {
    let color: Color
    var length: CGFloat = 6.5
    var inset: CGFloat = 4.0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            Path { p in
                // Top-left
                p.move(to: CGPoint(x: inset, y: inset + length))
                p.addLine(to: CGPoint(x: inset, y: inset))
                p.addLine(to: CGPoint(x: inset + length, y: inset))
                // Top-right
                p.move(to: CGPoint(x: w - inset - length, y: inset))
                p.addLine(to: CGPoint(x: w - inset, y: inset))
                p.addLine(to: CGPoint(x: w - inset, y: inset + length))
                // Bottom-left
                p.move(to: CGPoint(x: inset, y: h - inset - length))
                p.addLine(to: CGPoint(x: inset, y: h - inset))
                p.addLine(to: CGPoint(x: inset + length, y: h - inset))
                // Bottom-right
                p.move(to: CGPoint(x: w - inset - length, y: h - inset))
                p.addLine(to: CGPoint(x: w - inset, y: h - inset))
                p.addLine(to: CGPoint(x: w - inset, y: h - inset - length))
            }
            .stroke(color, lineWidth: 1.0)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Header Status Indicator (V4 Pulsing Status Dot on Standard Themes · A25X 3-LED Column on A25X Only)

struct HeaderStatusIndicator: View {
    let signalActive: Bool
    let beatLocked: Bool
    let dropBloom: Bool
    var beatFlash: Float = 0
    let palette: ThemePalette

    var body: some View {
        if palette.isA25X {
            SignalLEDStack(
                signalActive: signalActive,
                beatLocked: beatLocked,
                dropBloom: dropBloom,
                beatFlash: beatFlash,
                palette: palette
            )
        } else {
            let pulse = signalActive ? Double(max(0, min(1, max(beatFlash, dropBloom ? 0.85 : 0)))) : 0
            ZStack {
                if signalActive {
                    Circle()
                        .fill(palette.activeFill.opacity(0.24 + pulse * 0.28))
                        .frame(width: 12 + pulse * 3.5, height: 12 + pulse * 3.5)
                        .animation(.easeOut(duration: 0.09), value: pulse)
                }
                Circle()
                    .fill(signalActive ? palette.activeFill : palette.textDim.opacity(0.42))
                    .frame(width: 6.5, height: 6.5)
                    .shadow(color: signalActive ? palette.activeFill.opacity(0.45) : .clear, radius: 2.5)
                    .animation(.easeOut(duration: 0.14), value: signalActive)
            }
            .frame(width: 14, height: 14)
            .help(signalActive ? "Engine active" : "Engine idle")
        }
    }
}

// MARK: - UI-14 3 Stacked Micro Signal-LED Squares (A25X Dot Column + Live Beat Pulse)

struct SignalLEDStack: View {
    let signalActive: Bool
    let beatLocked: Bool
    let dropBloom: Bool
    var beatFlash: Float = 0
    let palette: ThemePalette

    var body: some View {
        VStack(spacing: 2.6) {
            ledDot(lit: dropBloom, color: palette.activeFill, pulse: dropBloom ? 1.0 : 0)
            ledDot(lit: beatLocked, color: palette.telemetryCyan, pulse: beatLocked ? Double(beatFlash) : 0)
            ledDot(lit: signalActive, color: palette.theme == .studioBlack ? palette.telemetryCyan : palette.textPrimary, pulse: signalActive ? Double(beatFlash) : 0)
        }
        .help("Signal LEDs: Active Audio · Beat-Grid Lock · Drop-Bloom")
    }

    private func ledDot(lit: Bool, color: Color, pulse: Double) -> some View {
        let clampedPulse = max(0, min(1, pulse))
        return Circle()
            .fill(lit ? color : palette.textDim.opacity(0.30))
            .frame(width: 4.5, height: 4.5)
            .scaleEffect(lit ? (1.0 + clampedPulse * 0.28) : 1.0)
            .shadow(color: lit ? color.opacity(0.55 + clampedPulse * 0.45) : .clear, radius: 2.2 + clampedPulse * 3.0)
            .animation(.easeOut(duration: 0.09), value: lit)
            .animation(.easeOut(duration: 0.08), value: clampedPulse)
    }
}

// MARK: - Themed Toggle

struct ThemedToggle: View {
    let isOn: Bool
    let palette: ThemePalette
    var compact: Bool = false
    var onToggle: () -> Void

    var body: some View {
        let width: CGFloat  = compact ? 33 : 42
        let height: CGFloat = compact ? 18.5 : 23
        let knob: CGFloat   = compact ? 12.5 : 17
        let pad: CGFloat    = 3

        Button(action: onToggle) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? palette.activeFill : palette.surfaceHi)
                    .overlay(
                        Capsule()
                            .strokeBorder(isOn ? palette.activeFill : palette.borderHi, lineWidth: 1)
                    )
                    .frame(width: width, height: height)

                Circle()
                    .fill(isOn ? palette.activeInk : palette.inactiveKnob)
                    .frame(width: knob, height: knob)
                    .padding(pad)
                    .shadow(color: .black.opacity(0.28), radius: 1.5, y: 0.75)
            }
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isOn)
        }
        .buttonStyle(TactileSpringButtonStyle())
    }
}

// MARK: - Themed Slider with UI-12 Precision Ticks & #48 Machined-Knob Force Touch Detents

struct ThemedSlider: View {
    @Binding var value: Double
    let palette: ThemePalette
    var compact: Bool = false
    var showScaleTicks: Bool = true
    var onDetent: ((_ atEndStop: Bool) -> Void)? = nil
    var onEditingEnded: (() -> Void)? = nil

    @State private var isDragging = false
    @State private var isHovering = false
    @State private var lastNotchBucket: Int = -1

    var body: some View {
        VStack(spacing: compact ? 2.5 : 3.5) {
            GeometryReader { geo in
                let trackWidth = max(1, geo.size.width)
                let clamped = max(0, min(1, value))
                let baseKnob: CGFloat = compact ? 11 : 13
                let knobSize: CGFloat = isDragging ? (baseKnob + 3) : (isHovering ? (baseKnob + 1.8) : baseKnob)
                let trackH: CGFloat   = compact ? 4 : 5
                let xPos = CGFloat(clamped) * (trackWidth - knobSize) + knobSize * 0.5

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.surfaceHi)
                        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
                        .frame(height: trackH)

                    Capsule()
                        .fill(palette.activeFill)
                        .frame(width: max(trackH, xPos), height: trackH)

                    Circle()
                        .fill(palette.theme == .clear && !palette.isDark ? Color(white: 0.12) : Color.white)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    (palette.theme == .accent || palette.theme == .studioBlack)
                                        ? palette.activeFill.opacity(0.90)
                                        : Color.black.opacity(0.38),
                                    lineWidth: (palette.theme == .accent || palette.theme == .studioBlack) ? 1.5 : 1
                                )
                        )
                        .frame(width: knobSize, height: knobSize)
                        .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                        .position(x: xPos, y: geo.size.height * 0.5)
                        .animation(.easeOut(duration: 0.11), value: isDragging)
                        .animation(.easeOut(duration: 0.11), value: isHovering)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let firstDrag = !isDragging
                            isDragging = true
                            let pct = max(0.0, min(1.0, Double(drag.location.x / trackWidth)))
                            let prevVal = value
                            value = pct
                            if !firstDrag {
                                checkDetentCrossing(prev: prevVal, next: pct)
                            } else {
                                lastNotchBucket = notchBucket(for: pct)
                            }
                        }
                        .onEnded { _ in
                            isDragging = false
                            lastNotchBucket = -1
                            onEditingEnded?()
                        }
                )
                .onHover { hovering in
                    isHovering = hovering
                }
            }
            .frame(height: compact ? 16 : 20)

            // UI-12 Precision 0 / 25 / 50 / 75 / 100% scale ticks
            if showScaleTicks {
                HStack(spacing: 0) {
                    ForEach(0..<5, id: \.self) { idx in
                        Rectangle()
                            .fill((idx == 0 || idx == 2 || idx == 4) ? palette.textDim.opacity(0.55) : palette.textDim.opacity(0.32))
                            .frame(width: 1, height: (idx == 0 || idx == 4) ? 4 : 3)
                        if idx < 4 { Spacer(minLength: 0) }
                    }
                }
                .padding(.horizontal, compact ? 5 : 6)
            }
        }
    }

    private func notchBucket(for v: Double) -> Int {
        if v <= 0.008 { return 0 }
        if v >= 0.992 { return 4 }
        if abs(v - 0.25) < 0.028 { return 1 }
        if abs(v - 0.50) < 0.028 { return 2 }
        if abs(v - 0.75) < 0.028 { return 3 }
        return -1
    }

    private func checkDetentCrossing(prev: Double, next: Double) {
        guard let onDetent else { return }
        if (next <= 0.006 && prev > 0.006) || (next >= 0.994 && prev < 0.994) {
            if lastNotchBucket != (next <= 0.006 ? 0 : 4) {
                lastNotchBucket = next <= 0.006 ? 0 : 4
                onDetent(true)
            }
            return
        }
        let notches: [(Double, Int)] = [(0.25, 1), (0.50, 2), (0.75, 3)]
        for (mark, bucket) in notches {
            if (prev < mark && next >= mark) || (prev > mark && next <= mark) {
                if lastNotchBucket != bucket {
                    lastNotchBucket = bucket
                    onDetent(false)
                }
                return
            }
        }
    }
}

// MARK: - Themed Checkbox

struct ThemedCheckbox: View {
    let label: String
    let isChecked: Bool
    let palette: ThemePalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6.5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isChecked ? palette.activeFill : Color.clear)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(isChecked ? palette.activeFill : palette.borderHi, lineWidth: 1.2)
                        )
                        .frame(width: 14, height: 14)

                    if isChecked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(palette.activeInk)
                    }
                }
                Text(label)
                    .font(.system(size: 10.6, weight: .medium))
                    .foregroundStyle(isChecked ? palette.textPrimary : palette.textMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileSpringButtonStyle())
    }
}

// MARK: - 5-Circle Theme Switcher (Black & White · Clear Glass · System Accent · Black Studio UI-21 · Liquid Glass UI-22)

struct ThemeSwitcherCircles: View {
    @Binding var selectedRaw: String
    let palette: ThemePalette

    var body: some View {
        HStack(spacing: 5) {
            ForEach(AppTheme.allCases) { option in
                let isSelected = (selectedRaw == option.rawValue)
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectedRaw = option.rawValue
                    }
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(
                                isSelected ? palette.textPrimary.opacity(0.95) : palette.borderHi.opacity(0.75),
                                lineWidth: isSelected ? 1.5 : 0.85
                            )
                            .frame(width: 14.5, height: 14.5)

                        switch option {
                        case .blackWhite:
                            ZStack {
                                Circle().fill(Color.black)
                                Circle()
                                    .trim(from: 0, to: 0.5)
                                    .fill(Color.white)
                                    .rotationEffect(.degrees(-45))
                            }
                            .frame(width: 9.0, height: 9.0)

                        case .clear:
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.72), Color(white: 0.62).opacity(0.26)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.5))
                                .frame(width: 9.0, height: 9.0)

                        case .accent:
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 9.0, height: 9.0)

                        case .studioBlack:
                            // Matte OLED black circle with A25X orange-red signal core
                            ZStack {
                                Circle().fill(Color(white: 0.05))
                                Circle()
                                    .fill(Color(red: 1.0, green: 0.31, blue: 0.19))
                                    .frame(width: 4.4, height: 4.4)
                            }
                            .frame(width: 9.0, height: 9.0)

                        case .liquidGlass:
                            // Apple Liquid Glass refractive droplet circle
                            Circle()
                                .fill(
                                    AngularGradient(
                                        colors: [
                                            Color(red: 0.52, green: 0.85, blue: 1.0),
                                            Color.white.opacity(0.95),
                                            Color(red: 0.98, green: 0.45, blue: 0.42).opacity(0.85),
                                            Color(red: 0.35, green: 0.72, blue: 1.0),
                                            Color(red: 0.52, green: 0.85, blue: 1.0)
                                        ],
                                        center: .center
                                    )
                                )
                                .overlay(
                                    Circle().strokeBorder(Color.white.opacity(0.85), lineWidth: 0.8)
                                )
                                .frame(width: 9.0, height: 9.0)
                        }
                    }
                    .frame(width: 15.5, height: 15.5)
                    .contentShape(Circle())
                }
                .buttonStyle(TactileSpringButtonStyle())
                .help(option.label)
            }
        }
    }
}

// MARK: - UI-1 Horizontal Scrolling Gliding 4-Tab Bar (Zero Truncation + Auto-Scroll to Selection)

struct SectionPillSwitcher: View {
    @Binding var selection: PopoverSection
    let hapticsActive: Bool
    let lightActive: Bool
    let studioActive: Bool
    let telemetryActive: Bool
    let palette: ThemePalette

    @Namespace private var tabNamespace
    @State private var hoveredTab: PopoverSection? = nil

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(PopoverSection.allCases) { sec in
                        let isSelected = (selection == sec)
                        let dotLit: Bool = {
                            switch sec {
                            case .vibeHaptics: return hapticsActive
                            case .vibeLight:   return lightActive
                            case .vibeStudio:  return studioActive
                            case .telemetry:   return telemetryActive
                            }
                        }()

                        Button {
                            // VP-5: Animate ONLY the gliding pill & horizontal scroll (never warp popover outer frame!)
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                selection = sec
                                proxy.scrollTo(sec, anchor: .center)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: sec.systemIcon)
                                    .font(.system(size: 9.0, weight: .semibold))
                                Text(sec.title)
                                    .font(palette.isA25X
                                        ? VibeFonts.hud(10.6, weight: .semiBold)
                                        : .system(size: 10.2, weight: isSelected ? .semibold : .medium))
                                    .tracking(palette.isA25X ? 0.5 : 0.0)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                if dotLit {
                                    Circle()
                                        .fill(isSelected ? palette.activeInk.opacity(0.88) : palette.activeFill)
                                        .frame(width: 4.2, height: 4.2)
                                }
                            }
                            .foregroundStyle(isSelected ? palette.activeInk : (hoveredTab == sec ? palette.textPrimary : palette.textMuted))
                            .shadow(color: isSelected ? .clear : palette.glassTextShadow, radius: 1.0, y: 0.4)
                            .padding(.vertical, 5.5)
                            .padding(.horizontal, 10.5)
                            .background {
                                if isSelected {
                                    if palette.theme == .liquidGlass {
                                        ZStack {
                                            Capsule().fill(palette.activeFill.opacity(0.86))
                                            Capsule().fill(
                                                LinearGradient(
                                                    colors: [Color.white.opacity(0.28), Color.clear],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                )
                                            )
                                            Capsule().strokeBorder(Color.white.opacity(0.60), lineWidth: 0.75)
                                        }
                                        .matchedGeometryEffect(id: "activeTabCapsule", in: tabNamespace)
                                    } else {
                                        Capsule()
                                            .fill(palette.activeFill)
                                            .matchedGeometryEffect(id: "activeTabCapsule", in: tabNamespace)
                                    }
                                } else if hoveredTab == sec {
                                    Capsule()
                                        .fill(palette.surfaceHi.opacity(0.55))
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .id(sec)
                        .buttonStyle(TactileSpringButtonStyle())
                        .onHover { inside in
                            hoveredTab = inside ? sec : (hoveredTab == sec ? nil : hoveredTab)
                        }
                    }
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 3)
            }
            .onAppear {
                proxy.scrollTo(selection, anchor: .center)
            }
            .onChange(of: selection) { _, newSelection in
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    proxy.scrollTo(newSelection, anchor: .center)
                }
            }
        }
        .clipShape(Capsule())
        .modifier(TabBarTrackModifier(palette: palette))
    }
}

private struct TabBarTrackModifier: ViewModifier {
    let palette: ThemePalette

    func body(content: Content) -> some View {
        if palette.theme == .liquidGlass {
            content
                .background(
                    ZStack {
                        Capsule().fill(Color.white.opacity(palette.isDark ? 0.065 : 0.16))
                        Capsule().fill(
                            LinearGradient(
                                colors: [Color.white.opacity(palette.isDark ? 0.14 : 0.30), Color.clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                )
                .overlay(Capsule().strokeBorder(palette.liquidGlassRimGradient, lineWidth: 0.8).allowsHitTesting(false))
        } else {
            content
                .background(Capsule().fill(palette.surface))
                .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.95))
        }
    }
}

// MARK: - UI-15 / UI-17 Decluttered Single-Line Toggle Row (Dynamic Sub-Line Only + .help Tooltip)

struct ModeToggleRow: View {
    let title: String
    let tooltip: String
    var liveSubtext: String? = nil
    let isOn: Bool
    var dimmed: Bool = false
    let palette: ThemePalette
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1.0) {
                Text(title)
                    .font(.system(size: 10.9, weight: .medium))
                    .foregroundStyle(isOn && !dimmed ? palette.textPrimary : palette.textMuted)
                    .shadow(color: palette.glassTextShadow, radius: 1.0, y: 0.4)
                    .lineLimit(1)

                if let liveSubtext, !liveSubtext.isEmpty {
                    Text(liveSubtext)
                        .font(.system(size: 8.6, weight: .regular))
                        .foregroundStyle(palette.telemetryCyan.opacity(0.85))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: action)
        }
        .opacity(dimmed ? 0.48 : 1.0)
        .help(tooltip)
    }
}

// MARK: - Inline Compact Capsule Menu Pill Helper

struct InlineBubbleMenu<Content: View>: View {
    let label: String
    let active: Bool
    let palette: ThemePalette
    let tooltip: String
    @ViewBuilder let menuContent: () -> Content

    var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 3.5) {
                Text(label)
                    .font(.system(size: 9.2, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.0, weight: .semibold))
            }
            .foregroundStyle(active ? palette.textPrimary : palette.textMuted)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 2.2)
            .modifier(InlineMenuPillSurface(palette: palette, active: active))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(tooltip)
    }
}

private struct InlineMenuPillSurface: ViewModifier {
    let palette: ThemePalette
    let active: Bool

    func body(content: Content) -> some View {
        if palette.theme == .liquidGlass {
            content
                .background(
                    ZStack {
                        Capsule().fill(Color.white.opacity(active ? (palette.isDark ? 0.13 : 0.26) : (palette.isDark ? 0.065 : 0.15)))
                        Capsule().fill(
                            LinearGradient(
                                colors: [Color.white.opacity(palette.isDark ? 0.16 : 0.30), Color.clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                )
                .overlay(Capsule().strokeBorder(palette.liquidGlassRimGradient, lineWidth: 0.75).allowsHitTesting(false))
        } else {
            content
                .background(Capsule().fill(active ? palette.surfaceHi : palette.surface))
                .overlay(Capsule().strokeBorder(active ? palette.borderHi : palette.border, lineWidth: 0.9))
        }
    }
}

// MARK: - Live Tactile Intensity Meter (with UI-11 Corner Reticles + Draw 2.0 Drum Pads & Ripple)

struct LiveIntensityMeter: View {
    let bars: [Float]
    let level: Float
    let beatFlash: Float
    let dropBloomFlash: Float
    let isVisuallyLive: Bool
    let isDrawMode: Bool
    let drawTexture: DrawTexture
    let activePadIndex: Int
    let rippleEnergy: Float
    let ripplePhase: Float
    let statusLabel: String
    let palette: ThemePalette

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if isDrawMode && drawTexture == .drumPads {
                    drumPadsMiniVisualizer
                } else if isDrawMode && drawTexture == .ripple {
                    rippleMiniVisualizer
                } else {
                    spectrumVisualizer
                }

                // UI-11 Corner Reticle Brackets scoped exclusively to A25X theme
                if palette.isA25X {
                    CornerReticlesOverlay(
                        color: palette.textPrimary.opacity(isVisuallyLive ? 0.24 : 0.12)
                    )
                }
            }
            .frame(height: 44)
            .hardwareCard(palette: palette, cornerRadius: 10, highlight: isVisuallyLive && max(beatFlash, dropBloomFlash) > 0.35)

            HStack(spacing: 10) {
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.surfaceHi)
                            .frame(height: 3)

                        Capsule()
                            .fill(palette.activeFill.opacity(isVisuallyLive ? 0.94 : 0.22))
                            .frame(width: max(0, w * CGFloat(isVisuallyLive ? level : 0)), height: 3)
                            .animation(.easeOut(duration: 0.06), value: level)
                    }
                }
                .frame(height: 3)

                Text(statusLabel)
                    .font(VibeFonts.mono(8.9, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isVisuallyLive && level > 0.02 ? palette.telemetryCyan : palette.textDim)
                    .frame(minWidth: 94, alignment: .trailing)
            }
        }
    }

    private var spectrumVisualizer: some View {
        ZStack {
            Rectangle()
                .fill(palette.textPrimary.opacity(0.06))
                .frame(height: 1)
                .padding(.horizontal, 14)

            HStack(alignment: .center, spacing: 4.2) {
                ForEach(0..<bars.count, id: \.self) { idx in
                    let raw = isVisuallyLive ? bars[idx] : 0
                    let centerBias = isDrawMode
                        ? 0.85
                        : (1.0 - abs(Double(idx) - Double(bars.count - 1) / 2.0) / Double(bars.count / 2 + 1))
                    let height = max(3.0, min(33.0, CGFloat(raw) * CGFloat(20.0 + centerBias * 15.0) + (isVisuallyLive ? 3.5 : 2.5)))
                    let opacity = isVisuallyLive ? (0.26 + Double(raw) * 0.74) : 0.14
                    let usePeakColor = (palette.theme == .accent || palette.theme == .studioBlack) && raw > 0.34

                    Capsule()
                        .fill((usePeakColor ? palette.activeFill : palette.textPrimary).opacity(opacity))
                        .frame(width: 4, height: height)
                        .animation(.easeOut(duration: 0.065), value: height)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    /// Draw 2.0 Drum Pads 4-quadrant live pad indicator inside the 44 pt frame.
    private var drumPadsMiniVisualizer: some View {
        let topLabels = [("SUB TOM", 2), ("HI-HAT", 3)]
        let botLabels = [("808 KICK", 0), ("SNARE", 1)]
        return VStack(spacing: 3.5) {
            HStack(spacing: 5) {
                ForEach(topLabels, id: \.1) { item in
                    padTile(title: item.0, lit: activePadIndex == item.1)
                }
            }
            HStack(spacing: 5) {
                ForEach(botLabels, id: \.1) { item in
                    padTile(title: item.0, lit: activePadIndex == item.1)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func padTile(title: String, lit: Bool) -> some View {
        Text(title)
            .font(VibeFonts.mono(7.8, weight: .bold))
            .foregroundStyle(lit ? palette.activeInk : palette.textMuted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(lit ? palette.activeFill : palette.surfaceHi.opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .strokeBorder(lit ? palette.activeFill : palette.border, lineWidth: 0.8)
            )
            .animation(.easeOut(duration: 0.08), value: lit)
    }

    /// Draw 2.0 Concentric Ripple rings inside the 44 pt frame.
    private var rippleMiniVisualizer: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { ring in
                let p = (Double(ripplePhase) + Double(ring) * 0.33).truncatingRemainder(dividingBy: 1.0)
                let w = 22.0 + p * 230.0
                let h = 8.0 + p * 30.0
                let alpha = max(0, (1.0 - p) * Double(max(0.15, rippleEnergy)))
                Ellipse()
                    .strokeBorder(palette.activeFill.opacity(alpha), lineWidth: 1.2)
                    .frame(width: w, height: h)
            }
            Text("RIPPLE")
                .font(VibeFonts.mono(8.2, weight: .semibold))
                .foregroundStyle(palette.textDim)
        }
    }
}

// MARK: - Live Keyboard Glow Visualizer (with UI-11 Corner Reticles)

struct LiveKeyboardGlowVisualizer: View {
    let glowLevel: Float
    let dropBloom: Float
    let ceiling: Double
    let isLive: Bool
    let statusLabel: String
    let palette: ThemePalette

    private let rows: [[CGFloat]] = [
        [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1.3],
        [1.25, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1.05],
        [1.55, 1, 1, 1, 4.1, 1, 1, 1.35]
    ]

    var body: some View {
        let normGlow = isLive ? Double(max(0, min(1, glowLevel))) : 0.0
        let glowColor = (palette.theme == .accent || palette.theme == .studioBlack) ? palette.activeFill : palette.textPrimary

        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        RadialGradient(
                            colors: [
                                glowColor.opacity(isLive ? (0.06 + normGlow * 0.28) : 0.0),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 145
                        )
                    )
                    .padding(4)

                VStack(spacing: 4) {
                    ForEach(0..<rows.count, id: \.self) { rIdx in
                        HStack(spacing: 3.5) {
                            ForEach(0..<rows[rIdx].count, id: \.self) { kIdx in
                                let weight = rows[rIdx][kIdx]
                                let centerDist = abs(Double(kIdx) - Double(rows[rIdx].count - 1) * 0.5) / Double(max(1, rows[rIdx].count))
                                let keyAlpha = isLive
                                    ? max(0.10, min(0.95, 0.12 + normGlow * (0.86 - centerDist * 0.22)))
                                    : 0.10

                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(glowColor.opacity(keyAlpha * 0.35))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .strokeBorder(glowColor.opacity(keyAlpha), lineWidth: 0.85)
                                    )
                                    .frame(width: 16.5 * weight, height: 10)
                            }
                        }
                    }
                }
                .animation(.easeOut(duration: 0.08), value: normGlow)

                if palette.isA25X {
                    CornerReticlesOverlay(
                        color: palette.textPrimary.opacity(isLive ? 0.24 : 0.12)
                    )
                }
            }
            .frame(height: 54)
            .hardwareCard(palette: palette, cornerRadius: 10, highlight: isLive && dropBloom > 0.30)

            HStack(spacing: 10) {
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.surfaceHi)
                            .frame(height: 3)

                        Capsule()
                            .fill(palette.activeFill.opacity(isLive ? 0.92 : 0.22))
                            .frame(width: max(0, w * CGFloat(normGlow)), height: 3)
                            .animation(.easeOut(duration: 0.08), value: normGlow)
                    }
                }
                .frame(height: 3)

                Text(statusLabel)
                    .font(VibeFonts.mono(8.9, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isLive && normGlow > 0.02 ? palette.telemetryCyan : palette.textDim)
                    .frame(minWidth: 94, alignment: .trailing)
            }
        }
    }
}

// MARK: - Bottom-Right GitHub One-Click Updater Circle

struct UpdaterCornerControl: View {
    let status: UpdateStatus
    let palette: ThemePalette
    let onCheck: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            if let text = status.shortText {
                Text(text)
                    .font(VibeFonts.mono(8.2, weight: .semibold))
                    .foregroundStyle(status == .upToDate ? palette.telemetryCyan : palette.textMuted)
                    .lineLimit(1)
                    .transition(.opacity)
            }

            Button(action: onCheck) {
                ZStack {
                    Circle()
                        .fill(palette.surfaceHi)
                        .overlay(Circle().strokeBorder(palette.borderHi, lineWidth: 0.85))
                        .frame(width: 17, height: 17)

                    if status.isBusy {
                        SpinningUpdaterIcon(color: palette.textPrimary)
                    } else {
                        Image(systemName: status == .upToDate ? "checkmark" : "arrow.triangle.2.circlepath")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(status == .upToDate ? palette.telemetryCyan : palette.textPrimary)
                    }
                }
            }
            .buttonStyle(TactileSpringButtonStyle())
            .disabled(status.isBusy)
            .help("Check GitHub for VibePAD updates")
        }
    }
}

/// Dedicated self-contained spinning icon mounted ONLY while `status.isBusy == true`.
/// Unmounting immediately tears down the CoreAnimation repeatForever transaction at t = 0 ms.
private struct SpinningUpdaterIcon: View {
    let color: Color
    @State private var spinning = false

    var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(color)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 0.58).repeatForever(autoreverses: false)) {
                    spinning = true
                }
            }
    }
}

// MARK: - Mini Pill Button Style

struct ThemedMiniButtonStyle: ButtonStyle {
    let inverted: Bool
    let palette: ThemePalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 9.8, weight: .semibold))
            .foregroundStyle(inverted ? palette.activeInk : palette.textPrimary)
            .padding(.horizontal, 9.5)
            .padding(.vertical, 4.2)
            .themedCapsulePill(palette: palette, selected: inverted, interactive: true)
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .opacity(configuration.isPressed ? 0.84 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

// MARK: - Popover Glass / Liquid Glass Background & Window Chrome Styler (UI-21 & UI-22)

struct NeutralFrostedGlassView: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    init(material: NSVisualEffectView.Material = .popover) {
        self.material = material
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = .behindWindow
        nsView.state = .active
        nsView.isEmphasized = false
    }
}

/// Fallback optical backdrop strictly for macOS 14.2–15 when native macOS 26+ `NSGlassEffectView`
/// is unavailable on `NSPopoverFrame`. On macOS 26+, `PopoverWindowStyler` switches `NSPopoverFrame`'s
/// built-in `NSGlassEffectView` directly to `.clear`, so we render ZERO extra blur layers here!
struct LiquidGlassBackdropView: NSViewRepresentable {
    let isDark: Bool

    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            // Single-pass Liquid Glass: NSPopoverFrame's own NSGlassEffectView (.clear) provides
            // crystal-clear live wallpaper refraction with zero stacked frost!
            let clearView = NSView()
            clearView.wantsLayer = true
            clearView.layer?.backgroundColor = NSColor.clear.cgColor
            return clearView
        } else {
            let fx = NSVisualEffectView()
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.alphaValue = 0.72
            return fx
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if #available(macOS 26.0, *) {
            nsView.layer?.backgroundColor = NSColor.clear.cgColor
        } else if let fx = nsView as? NSVisualEffectView {
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.alphaValue = 0.72
        }
    }
}

struct PopoverBackgroundView: View {
    let theme: AppTheme
    let systemColorScheme: ColorScheme

    var body: some View {
        switch theme {
        case .blackWhite:
            Color.black
        case .accent:
            Color(white: 0.04)
        case .studioBlack:
            Color(red: 0.022, green: 0.022, blue: 0.026) // #060607 OLED A25X studio matte black
        case .clear:
            ZStack {
                NeutralFrostedGlassView(material: .popover)
                (systemColorScheme == .dark
                    ? Color(white: 0.14).opacity(0.32)
                    : Color(white: 0.96).opacity(0.42))
            }
        case .liquidGlass:
            if #available(macOS 26.0, *) {
                // Single-pass native macOS 26+ Liquid Glass (.regular) with a subtle dark smoked tint
                // so the glass reads deeper and richer while preserving Apple's native lensing & specular rim.
                Color.black.opacity(systemColorScheme == .dark ? 0.24 : 0.12)
            } else {
                ZStack {
                    LiquidGlassBackdropView(isDark: systemColorScheme == .dark)
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(systemColorScheme == .dark ? 0.10 : 0.24), location: 0.0),
                            .init(color: Color.clear, location: 0.30),
                            .init(color: Color.white.opacity(systemColorScheme == .dark ? 0.04 : 0.12), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .allowsHitTesting(false)
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(systemColorScheme == .dark ? 0.72 : 0.90), location: 0.0),
                                    .init(color: Color.white.opacity(0.10), location: 0.45),
                                    .init(color: Color.white.opacity(systemColorScheme == .dark ? 0.44 : 0.68), location: 1.0)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.0
                        )
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

struct PopoverWindowStyler: NSViewRepresentable {
    let theme: AppTheme

    func makeNSView(context: Context) -> StylerView {
        let view = StylerView()
        view.theme = theme
        return view
    }

    func updateNSView(_ nsView: StylerView, context: Context) {
        nsView.theme = theme
        nsView.applyWindowChrome()
    }

    /// Configures `NSPopover`'s native backing chrome (`NSGlassEffectView` on macOS 26+ / `NSVisualEffectView` on older macOS).
    /// - `.liquidGlass`: uses Apple's authentic native `NSGlassEffectView.style = .regular` (`tintColor = nil`)
    ///   with a pure `Color.clear` SwiftUI backdrop (single-pass Apple Liquid Glass, zero glass-on-glass).
    /// - `.clear`: uses classic frosted `NSVisualEffectView(material: .popover)` (hiding `NSGlassEffectView` on macOS 26+).
    /// - Solid themes: hides backing glass views so pure black / OLED `#060607` stays crisp with zero bleed.
    @MainActor
    static func applyChrome(to window: NSWindow, theme: AppTheme) {
        let frameView = window.contentView?.superview

        if let siblings = frameView?.subviews {
            for sub in siblings where sub !== window.contentView {
                if #available(macOS 26.0, *), let glass = sub as? NSGlassEffectView {
                    switch theme {
                    case .liquidGlass:
                        glass.isHidden = false
                        glass.style = .regular
                        glass.tintColor = nil
                    case .clear, .blackWhite, .accent, .studioBlack:
                        glass.isHidden = true
                    }
                } else if sub is NSVisualEffectView {
                    sub.isHidden = (theme != .clear)
                }
            }
        }

        switch theme {
        case .blackWhite:
            window.isOpaque = true
            window.backgroundColor = .black
            frameView?.wantsLayer = true
            frameView?.layer?.backgroundColor = NSColor.black.cgColor

        case .studioBlack:
            let oled = NSColor(red: 0.022, green: 0.022, blue: 0.026, alpha: 1.0)
            window.isOpaque = true
            window.backgroundColor = oled
            frameView?.wantsLayer = true
            frameView?.layer?.backgroundColor = oled.cgColor

        case .accent:
            let studioDark = NSColor(white: 0.04, alpha: 1.0)
            window.isOpaque = true
            window.backgroundColor = studioDark
            frameView?.wantsLayer = true
            frameView?.layer?.backgroundColor = studioDark.cgColor

        case .clear, .liquidGlass:
            window.isOpaque = false
            window.backgroundColor = .clear
            frameView?.layer?.backgroundColor = nil
        }
        frameView?.needsDisplay = true
        window.invalidateShadow()
    }

    final class StylerView: NSView {
        var theme: AppTheme = .blackWhite
        private weak var observedWindow: NSWindow?
        private var resizeObserver: NSObjectProtocol?
        private var glassFrameObserver: NSObjectProtocol?
        private var appearanceObservation: NSKeyValueObservation?

        deinit {
            MainActor.assumeIsolated {
                detachWindowObservers()
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil || newWindow !== observedWindow {
                detachWindowObservers()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachWindowObserversIfNeeded()
            applyWindowChrome()
        }

        override func layout() {
            super.layout()
            applyWindowChrome()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyWindowChrome()
        }

        private func attachWindowObserversIfNeeded() {
            guard let window, window !== observedWindow else { return }
            detachWindowObservers()
            observedWindow = window

            // AppKit's NSPopoverFrame resets NSGlassView.style back to .regular (0) whenever the
            // popover resizes (tab switch) or changes effectiveAppearance (theme switch).
            // These zero-polling event hooks immediately re-lock .clear on the exact same cycle.
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyWindowChromeImmediate()
                }
            }

            appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    self?.applyWindowChromeImmediate()
                }
            }

            if #available(macOS 26.0, *),
               let frameView = window.contentView?.superview,
               let frameGlass = frameView.subviews.first(where: { $0 !== window.contentView && ($0 is NSGlassEffectView) }) {
                frameGlass.postsFrameChangedNotifications = true
                glassFrameObserver = NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification,
                    object: frameGlass,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.applyWindowChromeImmediate()
                    }
                }
            }
        }

        private func detachWindowObservers() {
            if let obs = resizeObserver {
                NotificationCenter.default.removeObserver(obs)
                resizeObserver = nil
            }
            if let obs = glassFrameObserver {
                NotificationCenter.default.removeObserver(obs)
                glassFrameObserver = nil
            }
            appearanceObservation?.invalidate()
            appearanceObservation = nil
            observedWindow = nil
        }

        private func applyWindowChromeImmediate() {
            guard let window else { return }
            PopoverWindowStyler.applyChrome(to: window, theme: theme)
        }

        func applyWindowChrome() {
            guard let window else { return }
            attachWindowObserversIfNeeded()
            PopoverWindowStyler.applyChrome(to: window, theme: theme)
            // Re-assert right after the current SwiftUI / NSPopoverFrame layout cycle settles
            // so colorScheme flips (dark -> nil) never leave NSGlassView snapped back to .regular.
            let targetTheme = theme
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.theme == targetTheme else { return }
                PopoverWindowStyler.applyChrome(to: window, theme: targetTheme)
            }
        }
    }
}
