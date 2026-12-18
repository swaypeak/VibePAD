// VibeStudioView.swift
// VibePAD V5 — Vibe Studio Developer & Creator Tab
//
// Module 1: Live Engine & Vibe Intelligence Scope ("What the Engines See" — 0% closed-tab CPU)
// Module 2: Custom Reactive Rig, 3 Pre-Loaded Signature Rigs (#84), "Base From" Cloner (#112),
//           Zero-Audio Test Beat Synthesizer (#111), Live HOLD A/B Compare (#83),
//           and 1-Click Copy / Paste / Export / Drag-and-Drop .vibepad Share (#81).

import SwiftUI
import UniformTypeIdentifiers

struct VibeStudioView: View {
    @ObservedObject var controller: VibeController
    let palette: ThemePalette

    @State private var isDropTargeted = false

    private var rig: StudioPresetConfig {
        controller.editingStudioRig
    }

    private var isRigArmed: Bool {
        controller.activeStudioRigID == rig.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            liveScopeCard
            customRigCard
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onDisappear {
            if controller.isComparingBaseline { controller.setComparingBaseline(false) }
            if controller.isTestBeatRunning { controller.stopStudioTestBeat() }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.telemetryCyan, lineWidth: isDropTargeted ? 1.8 : 0)
                .animation(.easeOut(duration: 0.14), value: isDropTargeted)
        )
    }

    // MARK: - Module 1: Live Engine & Vibe Intelligence Scope

    private var liveScopeCard: some View {
        let sc = controller.studioScope
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("VIBE INTELLIGENCE SCOPE")
                    .font(palette.sectionLabelFont(8.4))
                    .tracking(palette.isA25X ? 1.25 : 0.9)
                    .foregroundStyle(palette.telemetryCyan)

                Spacer()

                HStack(spacing: 4) {
                    Circle()
                        .fill(sc.beatConfidence > 0.45 ? palette.activeFill : palette.textDim.opacity(0.4))
                        .frame(width: 5, height: 5)
                    Text(sc.beatBPM >= 60 ? "\(Int(sc.beatBPM.rounded())) BPM" : "NO LOCK")
                        .font(VibeFonts.mono(8.0, weight: .semibold))
                        .foregroundStyle(sc.beatBPM >= 60 ? palette.textPrimary : palette.textDim)
                }

                Text("SYNC +\(sc.activeBluetoothDelayMs)MS")
                    .font(VibeFonts.mono(7.8, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
            }

            // 5 Live Scene Probability Bars (DROP, GROOVE, VOCAL, CINEMA, BALLAD)
            HStack(spacing: 5) {
                scopeBar(label: "DROP", value: sc.scene.dropWeight, accent: true)
                scopeBar(label: "GROOVE", value: sc.scene.grooveWeight, accent: false)
                scopeBar(label: "VOCAL", value: sc.scene.vocalFocusWeight, accent: false)
                scopeBar(label: "CINEMA", value: sc.scene.cinemaActionWeight, accent: false)
                scopeBar(label: "BALLAD", value: sc.scene.balladWeight, accent: false)
            }

            // Live Hardware Telemetry Strip
            HStack(spacing: 8) {
                Text(String(format: "MOTOR %.0f HZ", sc.engineFrequencyHz))
                    .font(VibeFonts.mono(7.8, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Text(String(format: "%.2f / 0.90 SAFE", sc.engineOutputLevel))
                    .font(VibeFonts.mono(7.8, weight: .semibold))
                    .foregroundStyle(sc.engineOutputLevel > 0.72 ? palette.activeFill : palette.telemetryCyan)

                Spacer()

                Text(String(format: "KB %d%% · %.0fK", sc.keyboardBrightnessPct, sc.sampleRateHz / 1000.0))
                    .font(VibeFonts.mono(7.8, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
            }
        }
        .padding(.horizontal, 9.5)
        .padding(.vertical, 8)
        .overlay {
            if palette.isA25X {
                CornerReticlesOverlay(color: palette.textPrimary.opacity(0.18), length: 5.5, inset: 3.5)
            }
        }
        .hardwareCard(palette: palette, cornerRadius: 10, highlight: sc.dropBloom > 0.3)
    }

    private func scopeBar(label: String, value: Float, accent: Bool) -> some View {
        let clamped = max(0.0, min(1.0, CGFloat(value)))
        return VStack(spacing: 2.5) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.surfaceHi)
                    Capsule()
                        .fill(accent ? palette.activeFill : palette.telemetryCyan)
                        .frame(width: max(2, geo.size.width * clamped))
                        .animation(.easeOut(duration: 0.08), value: clamped)
                }
            }
            .frame(height: 4)

            Text(label)
                .font(VibeFonts.mono(7.0, weight: .semibold))
                .foregroundStyle(clamped > 0.35 ? palette.textPrimary : palette.textDim)
                .lineLimit(1)
        }
    }

    // MARK: - Module 2: Custom Reactive Rig, Test Beat (#111), Base From (#112), HOLD A/B (#83) & .vibepad (#81)

    private var customRigCard: some View {
        VStack(alignment: .leading, spacing: 7.5) {
            // Top bar: Saved Rig Selector + Base From Cloner + Status
            HStack(spacing: 5) {
                InlineBubbleMenu(
                    label: rig.name,
                    active: isRigArmed,
                    palette: palette,
                    tooltip: "Select a saved Vibe Studio rig (3 signature rigs pre-loaded)"
                ) {
                    ForEach(controller.savedStudioRigs) { item in
                        Toggle(
                            item.name,
                            isOn: Binding(
                                get: { item.id == rig.id },
                                set: { selected in
                                    if selected {
                                        controller.selectStudioRigForEditing(item, activate: true)
                                    }
                                }
                            )
                        )
                    }
                    Divider()
                    Button("Duplicate Current Rig") {
                        controller.duplicateEditingStudioRig()
                    }
                    if controller.savedStudioRigs.count > 1 {
                        Button("Delete Current Rig", role: .destructive) {
                            controller.deleteEditingStudioRig()
                        }
                    }
                }

                // #112 "Base From ▾" Built-In Preset Cloner
                InlineBubbleMenu(
                    label: "Base From",
                    active: false,
                    palette: palette,
                    tooltip: "Clone a built-in Feel preset as your starting rig"
                ) {
                    ForEach(FeelPreset.allCases) { preset in
                        Button("Clone \(preset.title)") {
                            controller.cloneBuiltInToStudio(preset)
                        }
                    }
                }

                Spacer(minLength: 2)

                // Arm / Disarm Pill
                Button {
                    if isRigArmed {
                        controller.disarmStudioRig()
                    } else {
                        controller.activateStudioRig(rig)
                    }
                } label: {
                    Text(isRigArmed ? "ARMED" : "ARM")
                        .font(VibeFonts.mono(8.0, weight: .bold))
                        .foregroundStyle(isRigArmed ? palette.activeInk : palette.textPrimary)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(isRigArmed ? palette.activeFill : palette.surfaceHi))
                        .overlay(Capsule().strokeBorder(isRigArmed ? palette.activeFill : palette.borderHi, lineWidth: 0.9))
                }
                .buttonStyle(TactileSpringButtonStyle())
                .help("Activate this custom rig across Vibe Haptics & Vibe Light")
            }

            // Full 7-Parameter Audiophile Reactive Rig Sliders (120 Hz smooth drag + #48 detents)
            VStack(spacing: 4.5) {
                studioSliderRow(
                    label: "SUB / 808",
                    readout: "\(Int((rig.subWeight * 100).rounded()))%",
                    binding: Binding(
                        get: { Double(max(0, min(1, rig.subWeight))) },
                        set: { var m = rig; m.subWeight = Float($0); controller.updateEditingStudioRig(m) }
                    )
                )
                studioSliderRow(
                    label: "KICK / SNARE",
                    readout: "\(Int((rig.snapWeight * 100).rounded()))%",
                    binding: Binding(
                        get: { Double(max(0, min(1, rig.snapWeight))) },
                        set: { var m = rig; m.snapWeight = Float($0); controller.updateEditingStudioRig(m) }
                    )
                )
                studioSliderRow(
                    label: "VOCAL SHIMMER",
                    readout: "\(Int((rig.vocalWeight * 100).rounded()))%",
                    binding: Binding(
                        get: { Double(max(0, min(1, rig.vocalWeight))) },
                        set: { var m = rig; m.vocalWeight = Float($0); controller.updateEditingStudioRig(m) }
                    )
                )
                studioSliderRow(
                    label: "DROP BOOST",
                    readout: "\(Int((rig.dropBoost * 100).rounded()))%",
                    binding: Binding(
                        get: { Double(max(0, min(1, rig.dropBoost))) },
                        set: { var m = rig; m.dropBoost = Float($0); controller.updateEditingStudioRig(m) }
                    )
                )
                studioSliderRow(
                    label: "PITCH BIAS",
                    readout: "\(Int(rig.pitchBiasHz.rounded())) HZ",
                    binding: Binding(
                        get: { max(0, min(1, Double((rig.pitchBiasHz - 60.0) / 140.0))) },
                        set: { var m = rig; m.pitchBiasHz = Float(60.0 + $0 * 140.0); controller.updateEditingStudioRig(m) }
                    )
                )
                studioSliderRow(
                    label: "KB BASE FLOOR",
                    readout: "\(Int((rig.lightFloor * 100).rounded()))%",
                    binding: Binding(
                        get: { max(0, min(1, Double(rig.lightFloor / 0.50))) },
                        set: { var m = rig; m.lightFloor = Float($0 * 0.50); controller.updateEditingStudioRig(m) }
                    )
                )
                studioSliderRow(
                    label: "KB CONTRAST",
                    readout: String(format: "%.2fγ", rig.lightContrastGamma),
                    binding: Binding(
                        get: { max(0, min(1, Double((rig.lightContrastGamma - 0.8) / 1.4))) },
                        set: { var m = rig; m.lightContrastGamma = Float(0.8 + $0 * 1.4); controller.updateEditingStudioRig(m) }
                    )
                )
            }

            // Action Strip: #111 Test Beat · #83 HOLD A/B · #81 .vibepad Copy/Paste/Export
            HStack(spacing: 5) {
                // #111 Zero-Audio Test Beat Toggle
                Button {
                    controller.toggleStudioTestBeat()
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: controller.isTestBeatRunning ? "stop.fill" : "waveform.path")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(controller.isTestBeatRunning ? "Stop Beat" : "Test Beat")
                    }
                }
                .buttonStyle(ThemedMiniButtonStyle(inverted: controller.isTestBeatRunning, palette: palette))
                .help("Audition your rig on Trackpad & Keyboard in silence with an internal 122 BPM groove")

                // #83 Press-and-Hold A/B Baseline Compare Pill
                Text(controller.isComparingBaseline ? "BASELINE (A)" : "HOLD A/B")
                    .font(VibeFonts.mono(8.2, weight: .bold))
                    .foregroundStyle(controller.isComparingBaseline ? palette.activeInk : palette.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(controller.isComparingBaseline ? palette.telemetryCyan : palette.surfaceHi))
                    .overlay(Capsule().strokeBorder(controller.isComparingBaseline ? palette.telemetryCyan : palette.borderHi, lineWidth: 0.9))
                    .contentShape(Capsule())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !controller.isComparingBaseline {
                                    controller.setComparingBaseline(true)
                                }
                            }
                            .onEnded { _ in
                                controller.setComparingBaseline(false)
                            }
                    )
                    .help("Press and hold to compare your custom Studio rig against the built-in Feel preset")

                Spacer(minLength: 2)

                // #81 .vibepad Community Share Menu (Copy / Paste / Export)
                InlineBubbleMenu(
                    label: ".vibepad",
                    active: false,
                    palette: palette,
                    tooltip: "Copy, paste, export, or drop .vibepad community preset files here"
                ) {
                    Button("Copy .vibepad JSON") { controller.copyStudioRigToClipboard() }
                    Button("Import from Clipboard") { controller.importStudioRigFromClipboard() }
                    Divider()
                    Button("Export .vibepad File...") { controller.exportEditingStudioRigWithPanel() }
                }
            }

            if let msg = controller.studioStatusMessage {
                Text(msg)
                    .font(VibeFonts.mono(8.2, weight: .semibold))
                    .foregroundStyle(palette.telemetryCyan)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 9.5)
        .padding(.vertical, 8.5)
        .hardwareCard(palette: palette, cornerRadius: 10, highlight: isRigArmed)
    }

    private func studioSliderRow(label: String, readout: String, binding: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack {
                Text(label)
                    .font(palette.sectionLabelFont(7.9))
                    .tracking(palette.isA25X ? 0.9 : 0.65)
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Text(readout)
                    .font(VibeFonts.mono(8.6, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
            }
            ThemedSlider(
                value: binding,
                palette: palette,
                compact: true,
                showScaleTicks: false,
                onDetent: { atEnd in controller.triggerSliderDetent(atEndStop: atEnd) }
            )
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let first = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        let ctrl = controller
        Self.loadDroppedFileURL(from: first) { fileURL in
            DispatchQueue.main.async {
                ctrl.importStudioRigFromFileURL(fileURL, openStudioTab: false)
            }
        }
        return true
    }

    /// Nonisolated helper so `NSItemProvider.loadItem`'s background XPC callback never inherits
    /// `@MainActor` isolation from `VibeStudioView` (prevents Swift 6 `_swift_task_checkIsolatedSwift` trap).
    private nonisolated static func loadDroppedFileURL(
        from provider: NSItemProvider,
        completion: @escaping @Sendable (URL) -> Void
    ) {
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let u = item as? URL {
                url = u
            } else {
                url = nil
            }
            if let fileURL = url {
                completion(fileURL)
            }
        }
    }
}
