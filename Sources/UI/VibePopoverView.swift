// VibePopoverView.swift
// VibePAD V5 — Main Popover UI & First-Time Setup
//
// Upgrades & Fixes:
//   - VP-1: Zero shadow @AppStorage mirrors (binds directly to @ObservedObject controller)
//   - VP-5: Screen-safe 344 pt width + dynamic maxHeight scroll container (zero top-header clipping on tab switch)
//   - UI-1: Gliding 4-tab bar (Vibe Haptics · Vibe Light · Vibe Studio · Telemetry)
//   - UI-2: Tactile spring press bounce & hover highlights across all controls
//   - UI-11/12/14: DINAlternate-Bold + SF Mono typography, corner reticles, slider ticks & 3 signal LEDs
//   - UI-15/17: Clean single-line toggles with .help(...) hover tooltips
//   - UI-21 & UI-22: 5 theme circles incl. Black Studio & Apple Liquid Glass
//   - #47: Beat-breathing active pill glow while popover is open
//   - #48: Machined-knob Force Touch slider detents
//   - #91: Per-event Mac Haptics Events ▾ checklist dropdown + All On / Minimal presets
//   - Inline Live Mic filter bubble (Music & Claps / Voice & Everything)
//   - 2x3 Keyboard Lighting grid (Music Glow, Beat Pulse, Cinema Glow, Vocal Glow, Auto Scene, Calm Breath)

import AppKit
import SwiftUI

struct VibePopoverView: View {
    @ObservedObject var controller: VibeController
    @AppStorage(VibeDefaultsKeys.theme) private var themeRaw: String = AppTheme.blackWhite.rawValue
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var showAbout = false

    let onThemeChange: (AppTheme) -> Void
    let onQuit: () -> Void

    private let topRowPresets: [FeelPreset] = [.bassOnly, .rhythmBass, .cinema]
    private let bottomRowPresets: [FeelPreset] = [.lyrics, .fullSong, .subtle]

    private let topRowLights: [KeyboardLightMode] = [.musicGlow, .beatPulse, .cinemaGlow]
    private let bottomRowLights: [KeyboardLightMode] = [.vocalGlow, .autoScene, .calmBreath]

    private var theme: AppTheme {
        AppTheme.fromStored(themeRaw)
    }

    private var palette: ThemePalette {
        ThemePalette(theme: theme, isDark: systemColorScheme == .dark)
    }

    private var isSleeping: Bool {
        if case .sleeping = controller.captureState { return true }
        return false
    }

    private var isTrackpadVisuallyLive: Bool {
        if controller.isRingtoneSyncActive { return !isSleeping }
        if controller.isDrawMode { return controller.shouldRunDrawMode }
        return controller.shouldRunMusicSync && !controller.isWaitingForFocusedApp && !isSleeping
    }

    private var isKeyboardVisuallyLive: Bool {
        if controller.shouldRunCalmBreath { return true }
        return controller.shouldRunKeyboardAudio && !controller.isWaitingForFocusedApp && !isSleeping
    }

    private var captureErrorMessage: String? {
        if case .error(let msg) = controller.captureState { return msg }
        return nil
    }

    private var isMicPermissionError: Bool {
        captureErrorMessage?.localizedCaseInsensitiveContains("microphone") == true
    }

    /// Screen-safe dynamic max height (VP-5) so the popover NEVER clips its top header under the menu bar.
    private var safeMaxPopoverHeight: CGFloat {
        let visibleH = NSScreen.main?.visibleFrame.height ?? 800
        return max(460, min(680, visibleH - 56))
    }

    var body: some View {
        ZStack {
            PopoverBackgroundView(theme: theme, systemColorScheme: systemColorScheme)
                .ignoresSafeArea()

            PopoverWindowStyler(theme: theme)
                .frame(width: 0, height: 0)

            Group {
                if !controller.hasCompletedFirstTimeSetup {
                    FirstTimeSetupView(controller: controller, palette: palette)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 14)
                } else {
                    // VP-5: Screen-safe vertical scroll container (zero scrollbars on normal screens;
                    // cleanly scrolls on compact laptops or when About is expanded without clipping header)
                    ScrollView(.vertical, showsIndicators: false) {
                        mainControlsView
                            .padding(.horizontal, 15)
                            .padding(.vertical, 13)
                    }
                    .frame(maxHeight: safeMaxPopoverHeight)
                }
            }
            .frame(width: 362)
        }
        .preferredColorScheme((theme == .clear || theme == .liquidGlass) ? nil : .dark)
        .onAppear {
            onThemeChange(theme)
        }
        .onChange(of: themeRaw) { _, _ in
            onThemeChange(theme)
        }
    }

    // MARK: - Main Popover Controls

    private var mainControlsView: some View {
        LiquidGlassContainerWrapper(isLiquidGlass: theme == .liquidGlass) {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Header: V4 Native Typography on Standard Themes · A25X Exo 2 + Saira Condensed ONLY on A25X Theme
                HStack(alignment: .center, spacing: 7) {
                    HeaderStatusIndicator(
                        signalActive: isTrackpadVisuallyLive || isKeyboardVisuallyLive,
                        beatLocked: controller.liveBeatConfidence >= 0.45 && controller.liveBPM >= 60,
                        dropBloom: max(controller.dropBloomFlash, controller.keyboardDropBloom) > 0.30,
                        beatFlash: max(controller.beatFlash, controller.keyboardDropBloom),
                        palette: palette
                    )

                    VStack(alignment: .leading, spacing: 0.5) {
                        Text(palette.brandTitleText)
                            .font(palette.brandTitleFont())
                            .tracking(palette.brandTitleTracking)
                            .foregroundStyle(palette.isA25X ? palette.activeFill : palette.textPrimary)
                            .shadow(color: palette.glassTextShadow, radius: 1.5, y: 0.5)
                        Text(palette.brandTaglineText)
                            .font(palette.brandTaglineFont())
                            .tracking(palette.brandTaglineTracking)
                            .foregroundStyle(palette.isA25X ? palette.telemetryCyan : palette.textMuted)
                            .shadow(color: palette.glassTextShadow, radius: 1.0, y: 0.5)
                    }

                    Spacer(minLength: 4)

                    ThemeSwitcherCircles(selectedRaw: $themeRaw, palette: palette)

                    if controller.activeSection != .telemetry {
                        ThemedToggle(
                            isOn: controller.isHeaderMasterOnForCurrentSection,
                            palette: palette,
                            onToggle: { controller.toggleHeaderMasterForCurrentSection() }
                        )
                    }
                }
                .frame(minHeight: 24)

            // 2. UI-1 Gliding 4-Tab Bar (Vibe Haptics · Vibe Light · Vibe Studio · Telemetry)
            SectionPillSwitcher(
                selection: $controller.activeSection,
                hapticsActive: controller.isEnabled || controller.isDrawMode,
                lightActive: controller.keyboardLightEnabled,
                studioActive: controller.activeStudioRigID != nil,
                telemetryActive: controller.isTelemetryTimerActive,
                palette: palette
            )

            // 3. Active Section Content
            switch controller.activeSection {
            case .vibeHaptics:
                vibeHapticsSectionView
            case .vibeLight:
                vibeLightSectionView
            case .vibeStudio:
                VibeStudioView(controller: controller, palette: palette)
            case .telemetry:
                VibeTelemetryView(controller: controller, palette: palette)
            }

            // 4. Expandable About Card
            if showAbout {
                VStack(alignment: .leading, spacing: 5) {
                    Text("VibePAD \(kVibePADVersionTag) by SwayPeak")
                        .font(palette.cardTitleFont(11.0))
                        .foregroundStyle(palette.textPrimary)
                    Text("Started from nospeaker's MultitouchSupport haptic bridge (by os6 & shiwang) and rebuilt into VibePAD V5: VibeEngine (100 Hz CoreAudio/vDSP tactile synthesis, Velvet Voice V5, Draw 2.0 & Mac Haptics), VibeLightEngine (zero-wear CoreBrightness keyboard lighting), Vibe Intelligence (embedded TinyML scene classifier), Vibe Link (millisecond Bluetooth & phase sync), Vibe Studio, and Live Telemetry & Trackpad Health Diagnostics. All audio is analyzed locally and never recorded or sent anywhere.")
                        .font(.system(size: 9.1, weight: .regular))
                        .lineSpacing(1.5)
                        .foregroundStyle(palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hardwareCard(palette: palette, cornerRadius: 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            dividerLine

            // 5. Footer: Launch at Login + Hotkey + About + Quit + Bottom Corner Credits & Updater
            VStack(alignment: .leading, spacing: 5.5) {
                HStack(alignment: .center, spacing: 8) {
                    ThemedCheckbox(
                        label: "Launch at Login",
                        isChecked: controller.launchAtLogin,
                        palette: palette,
                        action: { controller.setLaunchAtLogin(!controller.launchAtLogin) }
                    )

                    Spacer(minLength: 4)

                    Text("⌥⇧V")
                        .font(VibeFonts.mono(9.0, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 0.9)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .help("Global shortcut to toggle VibePAD Haptics on or off")

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showAbout.toggle()
                        }
                    } label: {
                        Text("About")
                            .font(.system(size: 10.2, weight: showAbout ? .semibold : .medium))
                            .foregroundStyle(showAbout ? palette.textPrimary : palette.textMuted)
                    }
                    .buttonStyle(TactileSpringButtonStyle())

                    Button("Quit", action: onQuit)
                        .font(.system(size: 10.2, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                        .buttonStyle(TactileSpringButtonStyle())
                }

                HStack(alignment: .center, spacing: 6) {
                    Text("\(kVibePADVersionTag) · Created by SwayPeak · Built off nospeaker")
                        .font(.system(size: 8.3, weight: .regular))
                        .foregroundStyle(palette.textDim.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Spacer(minLength: 4)

                    UpdaterCornerControl(
                        status: controller.updateStatus,
                        palette: palette,
                        onCheck: { controller.checkForUpdates() }
                    )
                }
            }
            }
        }
    }

    // MARK: - Section 1: Vibe Haptics (Trackpad)

    private var vibeHapticsSectionView: some View {
        VStack(alignment: .leading, spacing: 8.5) {
            LiveIntensityMeter(
                bars: controller.spectrumBars,
                level: controller.liveLevel,
                beatFlash: controller.beatFlash,
                dropBloomFlash: controller.dropBloomFlash,
                isVisuallyLive: isTrackpadVisuallyLive,
                isDrawMode: controller.isDrawMode,
                drawTexture: controller.drawTexture,
                activePadIndex: controller.activeDrawPadIndex,
                rippleEnergy: controller.drawRippleEnergy,
                ripplePhase: controller.drawRipplePhase,
                statusLabel: controller.trackpadStatusLabel,
                palette: palette
            )

            if let warning = controller.hardwareWarning ?? ((!controller.isDrawMode && !controller.isPausedByAutomation) ? captureErrorMessage : nil) {
                warningBanner(warning, isAudioErr: captureErrorMessage != nil && controller.hardwareWarning == nil)
            }

            // Main Tactile Intensity Slider (UI-12 Ticks + #48 Detents)
            VStack(alignment: .leading, spacing: 2.5) {
                HStack {
                    Text("INTENSITY")
                        .font(palette.sectionLabelFont(9.0))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    if controller.isBluetoothOutput && !controller.liveMicEnabled {
                        Text("BT +\(controller.activeBluetoothDelayMs)MS")
                            .font(VibeFonts.mono(7.4, weight: .semibold))
                            .foregroundStyle(palette.telemetryCyan)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.surface))
                            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.7))
                            .help("Vibe Link auto-syncs Bluetooth/AirPods latency (adjust in right-click menu)")
                    }
                    Spacer()
                    Text("\(Int((controller.intensity * 100).rounded()))%")
                        .font(palette.numericReadoutFont(10.6))
                        .foregroundStyle(palette.textPrimary)
                }

                ThemedSlider(
                    value: $controller.intensity,
                    palette: palette,
                    onDetent: { atEnd in controller.triggerSliderDetent(atEndStop: atEnd) }
                )
            }
            .opacity((controller.isEnabled || controller.isDrawMode || controller.isRingtoneSyncActive) ? 1.0 : 0.45)

            // 6 Feel Presets (2 x 3 Grid with #47 Beat-Breathing Glow)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("FEEL")
                        .font(palette.sectionLabelFont(9.0))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(feelSubtitleText)
                        .font(.system(size: 9.2, weight: .regular))
                        .foregroundStyle(controller.armedStudioRigName != nil ? palette.telemetryCyan : palette.textDim)
                        .lineLimit(1)
                }

                VStack(spacing: 5) {
                    HStack(spacing: 5) {
                        ForEach(topRowPresets) { item in presetPill(item) }
                    }
                    HStack(spacing: 5) {
                        ForEach(bottomRowPresets) { item in presetPill(item) }
                    }
                }
            }
            .opacity(controller.isDrawMode ? 0.42 : 1.0)

            dividerLine

            // Decluttered Single-Line Modes & Toggles (UI-15, UI-17)
            VStack(alignment: .leading, spacing: 6) {
                drawRow
                appFocusRow(dimmed: controller.liveMicEnabled)
                liveMicRow
                macHapticsCard

                ModeToggleRow(
                    title: "Headphones Only",
                    tooltip: "Pauses trackpad haptics automatically when using built-in speakers",
                    isOn: controller.headphonesOnly,
                    palette: palette,
                    action: { controller.headphonesOnly.toggle() }
                )

                ModeToggleRow(
                    title: "4-Finger Tap Toggle",
                    tooltip: (controller.fourFingerTapEnabled && controller.kbFourFingerTapEnabled)
                        ? "4-step eyes-free cycle: 1 Haptics ON · 2 Light ON · 3 Haptics OFF · 4 Light OFF"
                        : "Tap 4 fingers anywhere on the trackpad to toggle Vibe Haptics",
                    isOn: controller.fourFingerTapEnabled,
                    palette: palette,
                    action: { controller.fourFingerTapEnabled.toggle() }
                )

                ModeToggleRow(
                    title: "Auto-Pause on Call",
                    tooltip: "Pauses automatically while your microphone is active on a phone or video call",
                    isOn: controller.pauseOnCall,
                    palette: palette,
                    action: { controller.pauseOnCall.toggle() }
                )

                ModeToggleRow(
                    title: "Low Power Auto-Off",
                    tooltip: "Pauses automatically when macOS Low Power Mode is enabled",
                    isOn: controller.pauseInLowPowerMode,
                    palette: palette,
                    action: { controller.pauseInLowPowerMode.toggle() }
                )
            }
        }
    }

    private var feelSubtitleText: String {
        if controller.isRingtoneSyncActive { return "Syncing to incoming ringtone" }
        if controller.isDrawMode { return controller.drawTexture.shortDescription }
        if let studioName = controller.armedStudioRigName { return "STUDIO · \(studioName)" }
        return controller.preset.subtitle
    }

    // MARK: - Section 2: Vibe Light (Keyboard Lighting — 2 x 3 Grid)

    private var vibeLightSectionView: some View {
        VStack(alignment: .leading, spacing: 9) {
            LiveKeyboardGlowVisualizer(
                glowLevel: controller.keyboardLiveLevel,
                dropBloom: controller.keyboardDropBloom,
                ceiling: controller.keyboardBrightness,
                isLive: isKeyboardVisuallyLive,
                statusLabel: controller.keyboardStatusLabel,
                palette: palette
            )

            if let warning = controller.keyboardHardwareWarning ?? ((controller.shouldRunKeyboardAudio) ? captureErrorMessage : nil) {
                warningBanner(warning, isAudioErr: captureErrorMessage != nil && controller.keyboardHardwareWarning == nil)
            }

            // Conjoined Mac Keyboard Brightness Slider
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text("BRIGHTNESS")
                        .font(palette.sectionLabelFont(9.0))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)

                    Text("MAC SYNC")
                        .font(VibeFonts.mono(7.4, weight: .semibold))
                        .foregroundStyle(palette.isA25X ? palette.telemetryCyan : palette.textDim)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.2)
                        .background(Capsule().fill(palette.surface))
                        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))

                    Spacer()

                    Text("\(Int((controller.keyboardBrightness * 100).rounded()))%")
                        .font(palette.numericReadoutFont(10.6))
                        .foregroundStyle(palette.textPrimary)
                }

                ThemedSlider(
                    value: $controller.keyboardBrightness,
                    palette: palette,
                    onDetent: { atEnd in controller.triggerSliderDetent(atEndStop: atEnd) }
                )
            }
            .opacity(controller.keyboardHardwareWarning == nil ? 1.0 : 0.45)

            // 2 x 3 Keyboard Lighting Grid (Music Glow, Beat Pulse, Cinema Glow / Vocal Glow, Auto Scene, Calm Breath)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("LIGHTING")
                        .font(palette.sectionLabelFont(9.0))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(controller.armedStudioRigName.map { "STUDIO · \($0)" } ?? controller.keyboardLightMode.subtitle)
                        .font(.system(size: 9.1, weight: .regular))
                        .foregroundStyle(controller.armedStudioRigName != nil ? palette.telemetryCyan : palette.textDim)
                        .lineLimit(1)
                }

                VStack(spacing: 5) {
                    HStack(spacing: 5) {
                        ForEach(topRowLights) { mode in lightModePill(mode) }
                    }
                    HStack(spacing: 5) {
                        ForEach(bottomRowLights) { mode in lightModePill(mode) }
                    }
                }
            }
            .opacity(controller.keyboardHardwareWarning == nil ? 1.0 : 0.45)

            dividerLine

            // Decluttered Keyboard Controls
            VStack(alignment: .leading, spacing: 6.5) {
                ModeToggleRow(
                    title: "Soft Base Glow",
                    tooltip: "Keeps keys softly lit between beats during music; turn off for full dark-to-bright contrast",
                    isOn: controller.keyboardKeepSoftBase,
                    palette: palette,
                    action: { controller.keyboardKeepSoftBase.toggle() }
                )

                appFocusRow(dimmed: controller.liveMicEnabled || !controller.keyboardLightMode.needsAudioCapture)
                liveMicRow

                ModeToggleRow(
                    title: "4-Finger Tap Toggle",
                    tooltip: (controller.fourFingerTapEnabled && controller.kbFourFingerTapEnabled)
                        ? "4-step eyes-free cycle: 1 Haptics ON · 2 Light ON · 3 Haptics OFF · 4 Light OFF"
                        : "Tap 4 fingers anywhere on the trackpad to toggle Vibe Light",
                    isOn: controller.kbFourFingerTapEnabled,
                    palette: palette,
                    action: { controller.kbFourFingerTapEnabled.toggle() }
                )

                ModeToggleRow(
                    title: "Auto-Pause on Call",
                    tooltip: "Pauses lighting and restores native Mac brightness while on a call",
                    isOn: controller.kbPauseOnCall,
                    palette: palette,
                    action: { controller.kbPauseOnCall.toggle() }
                )

                ModeToggleRow(
                    title: "Low Power Auto-Off",
                    tooltip: "Pauses lighting and restores native Mac brightness in Low Power Mode",
                    isOn: controller.kbPauseInLowPowerMode,
                    palette: palette,
                    action: { controller.kbPauseInLowPowerMode.toggle() }
                )
            }
        }
    }

    // MARK: - Inline Rows (Draw 2.0, App Focus, Live Mic + Filter Bubble, Mac Haptics + Events ▾ #91)

    private var drawRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Draw")
                        .font(.system(size: 10.9, weight: .medium))
                        .foregroundStyle(controller.isDrawMode ? palette.textPrimary : palette.textMuted)

                    InlineBubbleMenu(
                        label: controller.drawTexture.title,
                        active: controller.isDrawMode,
                        palette: palette,
                        tooltip: controller.drawTexture.shortDescription
                    ) {
                        ForEach(DrawTexture.allCases) { tex in
                            Toggle(
                                tex.title,
                                isOn: Binding(
                                    get: { tex == controller.drawTexture },
                                    set: { selected in
                                        if selected { controller.selectDrawTexture(tex) }
                                    }
                                )
                            )
                        }
                    }
                }
                if controller.isDrawMode {
                    Text("Active · \(controller.drawTexture.shortDescription)")
                        .font(.system(size: 8.6, weight: .regular))
                        .foregroundStyle(palette.telemetryCyan.opacity(0.88))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            ThemedToggle(isOn: controller.isDrawMode, palette: palette, compact: true, onToggle: { controller.toggleDrawMode() })
        }
        .help("Feel your drawings on the trackpad (pauses music haptics while active)")
    }

    private func appFocusRow(dimmed: Bool) -> some View {
        let lockedText: String? = {
            guard !dimmed, controller.appFocusEnabled, controller.appFocusTarget == .playingNow,
                  let lbl = controller.appFocusSnapshot.activeAppLabel, !lbl.isEmpty else { return nil }
            switch lbl {
            case "YOUTUBE": return "Locked to YouTube"
            case "MUSIC":   return "Locked to Apple Music"
            case "SPOTIFY": return "Locked to Spotify"
            default:        return "Locked to \(lbl.capitalized)"
            }
        }()

        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("App Focus")
                        .font(.system(size: 10.9, weight: .medium))
                        .foregroundStyle(controller.appFocusEnabled && !dimmed ? palette.textPrimary : palette.textMuted)

                    InlineBubbleMenu(
                        label: controller.appFocusTarget.title,
                        active: controller.appFocusEnabled && !dimmed,
                        palette: palette,
                        tooltip: controller.appFocusTarget.shortDescription
                    ) {
                        ForEach(AppFocusTarget.allCases) { option in
                            Toggle(
                                option.title,
                                isOn: Binding(
                                    get: { option == controller.appFocusTarget },
                                    set: { selected in
                                        if selected { controller.selectAppFocusTarget(option) }
                                    }
                                )
                            )
                        }
                    }
                }
                if let lockedText {
                    Text(lockedText)
                        .font(.system(size: 8.6, weight: .regular))
                        .foregroundStyle(palette.telemetryCyan.opacity(0.85))
                }
            }
            Spacer(minLength: 4)
            ThemedToggle(isOn: controller.appFocusEnabled, palette: palette, compact: true, onToggle: { controller.toggleAppFocus() })
        }
        .opacity(dimmed ? 0.48 : 1.0)
        .help("Lock audio analysis to a specific app and remember its Vibe Haptics, Vibe Light & Studio presets")
    }

    private var liveMicRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Live Mic")
                        .font(.system(size: 10.9, weight: .medium))
                        .foregroundStyle(controller.liveMicEnabled ? palette.textPrimary : palette.textMuted)

                    InlineBubbleMenu(
                        label: controller.liveMicFilterMode.title,
                        active: controller.liveMicEnabled,
                        palette: palette,
                        tooltip: controller.liveMicFilterMode.shortDescription
                    ) {
                        ForEach(LiveMicFilterMode.allCases) { mode in
                            Toggle(
                                mode.title,
                                isOn: Binding(
                                    get: { mode == controller.liveMicFilterMode },
                                    set: { selected in
                                        if selected { controller.selectLiveMicFilter(mode) }
                                    }
                                )
                            )
                        }
                    }
                }
                if controller.liveMicEnabled && controller.isCalibratingMic {
                    Text("Calibrating room noise floor...")
                        .font(.system(size: 8.6, weight: .regular))
                        .foregroundStyle(palette.telemetryCyan)
                }
            }
            Spacer(minLength: 4)
            ThemedToggle(isOn: controller.liveMicEnabled, palette: palette, compact: true, onToggle: { controller.toggleLiveMic() })
        }
        .help("React to room music, claps, desk taps & voice (prefers Mac mic to protect AirPods stereo quality)")
    }

    /// Mac Haptics Card with #91 Per-Event `Events ▾` Dropdown + Dedicated Meter & Detent Slider
    private var macHapticsCard: some View {
        let isOn = controller.macHapticsEnabled
        let activeCount = controller.enabledMacHapticCategories.count
        let totalCount = MacHapticCategory.allCases.count

        return VStack(alignment: .leading, spacing: 5.5) {
            HStack(alignment: .center, spacing: 7) {
                Text("Mac Haptics")
                    .font(.system(size: 10.9, weight: .medium))
                    .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)

                // #91 Per-Event Filter Dropdown (native macOS checkmarks via Toggle)
                InlineBubbleMenu(
                    label: activeCount == totalCount ? "Events" : "Events (\(activeCount)/\(totalCount))",
                    active: isOn,
                    palette: palette,
                    tooltip: "Choose which macOS system events trigger haptic feedback"
                ) {
                    ForEach(MacHapticCategory.allCases) { cat in
                        Toggle(
                            cat.title,
                            isOn: Binding(
                                get: { controller.enabledMacHapticCategories.contains(cat) },
                                set: { enabled in
                                    if enabled {
                                        controller.enabledMacHapticCategories.insert(cat)
                                    } else {
                                        controller.enabledMacHapticCategories.remove(cat)
                                    }
                                }
                            )
                        )
                    }
                    Divider()
                    Button("All On") { controller.setMacHapticCategoryPreset(allOn: true) }
                    Button("Minimal") { controller.setMacHapticCategoryPreset(allOn: false) }
                }

                Spacer(minLength: 4)

                ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: { controller.toggleMacHaptics() })
            }

            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 6) {
                    Text("MAC HAPTICS METER")
                        .font(palette.sectionLabelFont(8.2))
                        .tracking(palette.isA25X ? 1.1 : 0.8)
                        .foregroundStyle(palette.textMuted)

                    if !controller.macHapticsLastBadge.isEmpty && isOn {
                        Text(controller.macHapticsLastBadge)
                            .font(VibeFonts.mono(7.5, weight: .bold))
                            .foregroundStyle(palette.activeInk)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.activeFill))
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }

                    Spacer()

                    Text("\(Int((controller.macHapticsIntensity * 100).rounded()))%")
                        .font(palette.numericReadoutFont(10.0))
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textDim)
                }

                HStack(spacing: 3) {
                    ForEach(0..<14, id: \.self) { idx in
                        let frac = Float(idx + 1) / 14.0
                        let lit = isOn && controller.macHapticsMeterLevel >= (frac - 0.06)
                        let baseCap = isOn && Float(controller.macHapticsIntensity) >= (frac - 0.04)
                        Capsule()
                            .fill(
                                lit
                                    ? palette.activeFill
                                    : (baseCap ? palette.textPrimary.opacity(0.20) : palette.surfaceHi)
                            )
                            .frame(height: lit ? 5.2 : 3.2)
                            .animation(.easeOut(duration: 0.09), value: lit)
                    }
                }
                .frame(height: 5.5)

                ThemedSlider(
                    value: $controller.macHapticsIntensity,
                    palette: palette,
                    compact: true,
                    showScaleTicks: false,
                    onDetent: { atEnd in controller.triggerSliderDetent(atEndStop: atEnd) },
                    onEditingEnded: {
                        if isOn { controller.triggerMacHapticsPreview(kind: .sliderPreview) }
                    }
                )
            }
            .opacity(isOn ? 1.0 : 0.42)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .hardwareCard(palette: palette, cornerRadius: 9, highlight: isOn)
        .help("System feedback for Scroller, Screen Edge Bumper, Volume, Brightness, Spaces, Track Skip, Charger, Battery, Drives & Wake")
    }

    // MARK: - Pills with #47 Beat-Breathing Active Glow & UI-2 Spring Press

    private func presetPill(_ item: FeelPreset) -> some View {
        let selected = (!controller.isDrawMode && controller.activeStudioRigID == nil && controller.preset == item)
        let glowPulse = selected ? Double(max(controller.beatFlash, controller.dropBloomFlash)) : 0.0

        return Button {
            if controller.isDrawMode { controller.isDrawMode = false }
            controller.selectPreset(item)
        } label: {
            Text(item.title)
                .font(.system(size: 10.2, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .foregroundStyle(selected ? palette.activeInk : palette.textMuted)
                .shadow(color: selected ? .clear : palette.glassTextShadow, radius: 1.0, y: 0.4)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5.8)
                .padding(.horizontal, 5)
                .themedCapsulePill(palette: palette, selected: selected, glowPulse: glowPulse, interactive: true)
        }
        .buttonStyle(TactileSpringButtonStyle())
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: selected)
        .help(item.subtitle)
    }

    private func lightModePill(_ mode: KeyboardLightMode) -> some View {
        let selected = (controller.activeStudioRigID == nil && controller.keyboardLightMode == mode)
        let glowPulse = selected ? Double(max(controller.keyboardDropBloom, controller.keyboardLiveLevel * 0.5)) : 0.0

        return Button {
            controller.selectKeyboardLightMode(mode)
        } label: {
            Text(mode.title)
                .font(.system(size: 10.2, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .foregroundStyle(selected ? palette.activeInk : palette.textMuted)
                .shadow(color: selected ? .clear : palette.glassTextShadow, radius: 1.0, y: 0.4)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6.2)
                .padding(.horizontal, 5)
                .themedCapsulePill(palette: palette, selected: selected, glowPulse: glowPulse, interactive: true)
        }
        .buttonStyle(TactileSpringButtonStyle())
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: selected)
        .help(mode.subtitle)
    }

    private func warningBanner(_ text: String, isAudioErr: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(text)
                .font(.system(size: 9.6, weight: .medium))
                .foregroundStyle(palette.textPrimary.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if isAudioErr {
                    Button(isMicPermissionError ? "Open Mic Settings" : "Open Settings") {
                        if isMicPermissionError { controller.openMicrophonePrivacySettings() }
                        else { controller.openAudioPrivacySettings() }
                    }
                    .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
                }
                Button("Retry") {
                    controller.retryHardwareAndAudio()
                }
                .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hardwareCard(palette: palette, cornerRadius: 8, highlight: true)
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(palette.border.opacity(0.75))
            .frame(height: 1)
    }
}

// MARK: - First-Time Setup Walkthrough (Refreshed for V5; Automatically Skipped for Migrated V4 Users)

struct FirstTimeSetupView: View {
    @ObservedObject var controller: VibeController
    let palette: ThemePalette
    @State private var step: Int = 0
    @State private var samplePulse: Bool = false

    private let totalSteps = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 8) {
                    if let iconImg = Bundle.main.image(forResource: "AppIcon") {
                        Image(nsImage: iconImg)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 0.5) {
                        Text("VibePAD \(kVibePADVersionTag)")
                            .font(palette.cardTitleFont(13.0))
                            .foregroundStyle(palette.textPrimary)
                        Text("First-time setup")
                            .font(.system(size: 9.2, weight: .regular))
                            .foregroundStyle(palette.textMuted)
                    }
                }
                Spacer(minLength: 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        controller.completeFirstTimeSetup(skipped: true)
                    }
                } label: {
                    Text("I'll learn it myself")
                        .font(.system(size: 9.2, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(palette.surface))
                        .overlay(Capsule().strokeBorder(palette.borderHi.opacity(0.8), lineWidth: 0.9))
                }
                .buttonStyle(TactileSpringButtonStyle())
            }

            HStack(spacing: 5) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Capsule()
                        .fill(idx <= step ? palette.activeFill : palette.surfaceHi)
                        .frame(height: 3)
                        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: step)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                switch step {
                case 0: stepAudioPrivacyCard
                case 1: stepTrackpadEngineCard
                default: stepKeyboardStudioCard
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hardwareCard(palette: palette, cornerRadius: 11, highlight: true)

            HStack(spacing: 8) {
                if step > 0 {
                    Button("Back") {
                        withAnimation(.easeInOut(duration: 0.18)) { step -= 1 }
                    }
                    .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
                } else {
                    Text("STEP 1 OF 3")
                        .font(VibeFonts.mono(9.0, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
                Spacer()
                if step < totalSteps - 1 {
                    Button("Continue →") {
                        withAnimation(.easeInOut(duration: 0.18)) { step += 1 }
                    }
                    .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
                } else {
                    Button("Start VibePAD V5") {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            controller.completeFirstTimeSetup(skipped: false)
                        }
                    }
                    .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
                }
            }
        }
    }

    private var stepAudioPrivacyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(palette.activeFill.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "waveform.and.magnifyingglass")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Private Local Audio")
                        .font(palette.cardTitleFont(12.2))
                        .foregroundStyle(palette.textPrimary)
                    Text("Zero drivers · 100% on-device")
                        .font(palette.isA25X ? VibeFonts.hud(9.0) : .system(size: 9.4, weight: .regular))
                        .tracking(palette.isA25X ? 0.6 : 0.0)
                        .foregroundStyle(palette.textDim)
                }
            }

            Text("Allow System Audio Recording Only when macOS prompts so VibePAD can analyze playing music locally with Vibe Intelligence & Bluetooth sync. Zero drivers · never recorded or uploaded.")
                .font(.system(size: 10.0, weight: .regular))
                .lineSpacing(2)
                .foregroundStyle(palette.textPrimary.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button {
                    controller.requestFirstLaunchAudioPermission()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: controller.setupAudioPermissionState == .granted ? "checkmark.circle.fill" : "lock.open.fill")
                            .font(.system(size: 10))
                        Text(controller.setupAudioPermissionState == .granted ? "Audio Ready" : "Allow System Audio")
                    }
                }
                .buttonStyle(ThemedMiniButtonStyle(inverted: controller.setupAudioPermissionState != .granted, palette: palette))

                if controller.setupAudioPermissionState == .needsPermission {
                    Button("Open Settings") { controller.openAudioPrivacySettings() }
                        .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
                }
            }
        }
    }

    private var stepTrackpadEngineCard: some View {
        VStack(alignment: .leading, spacing: 9.5) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(palette.activeFill.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Vibe Haptics & Telemetry")
                        .font(palette.cardTitleFont(12.2))
                        .foregroundStyle(palette.textPrimary)
                    Text("Force Touch trackpad synthesis")
                        .font(palette.isA25X ? VibeFonts.hud(9.0) : .system(size: 9.4, weight: .regular))
                        .tracking(palette.isA25X ? 0.6 : 0.0)
                        .foregroundStyle(palette.textDim)
                }
            }

            VStack(alignment: .leading, spacing: 5.5) {
                featureBullet(icon: "music.note", text: "6 Feel presets with 808 Restoration, Velvet Voice V5 & Cinema")
                featureBullet(icon: "hand.draw", text: "Draw 2.0 (Drum Pads & Ripple), Knurled Scroller & Edge Bumper")
                featureBullet(icon: "waveform.path.ecg", text: "Live Telemetry console, Trackpad Health & Actuator Self-Test")
            }

            Button {
                samplePulse = true
                controller.playOnboardingFeelSample()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { samplePulse = false }
            } label: {
                HStack(spacing: 5.5) {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Tap to Feel Sample")
                }
            }
            .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
            .scaleEffect(samplePulse ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.12), value: samplePulse)
        }
    }

    private var stepKeyboardStudioCard: some View {
        VStack(alignment: .leading, spacing: 9.5) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(palette.activeFill.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "keyboard.fill")
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Vibe Light & Vibe Studio")
                        .font(palette.cardTitleFont(12.2))
                        .foregroundStyle(palette.textPrimary)
                    Text("Perceptual keyboard lighting & custom rigs")
                        .font(palette.isA25X ? VibeFonts.hud(9.0) : .system(size: 9.4, weight: .regular))
                        .tracking(palette.isA25X ? 0.6 : 0.0)
                        .foregroundStyle(palette.textDim)
                }
            }

            VStack(alignment: .leading, spacing: 5.5) {
                featureBullet(icon: "sun.max.fill", text: "6 zero-wear CoreBrightness modes incl. Cinema Glow & Auto Scene")
                featureBullet(icon: "waveform.path.ecg", text: "Vibe Studio live scope, custom reactive rigs & .vibepad sharing")
                featureBullet(icon: "sparkles", text: "5 themes including Black Studio & authentic Apple Liquid Glass")
            }

            if controller.keyboardHardwareWarning == nil {
                Button {
                    controller.playOnboardingGlowPreview()
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Preview Keyboard Glow")
                    }
                }
                .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
            }
        }
    }

    private func featureBullet(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 9.2, weight: .semibold))
                .foregroundStyle(palette.telemetryCyan)
                .frame(width: 13, alignment: .center)
                .padding(.top, 1.5)
            Text(text)
                .font(.system(size: 9.8, weight: .regular))
                .foregroundStyle(palette.textPrimary.opacity(0.86))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
