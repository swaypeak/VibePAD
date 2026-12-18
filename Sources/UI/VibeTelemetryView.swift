// VibeTelemetryView.swift
// VibePAD V5 — Flagship Live Telemetry, Engine Graphs, Trackpad Health & Actuator Self-Test Console
//
// Strictly 100% live app + macOS telemetry (ZERO fake or hardcoded metrics) and 0.0% idle CPU
// when closed or viewing another tab.

import AppKit
import SwiftUI

struct VibeTelemetryView: View {
    @ObservedObject var controller: VibeController
    let palette: ThemePalette

    private var snap: VibeTelemetrySnapshot { controller.telemetrySnapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            footprintAndCopyCard
            pipelineLatencyCard
            engineSparklinesCard
            audioAnalyzerCard
            intelligenceAndLinkCard
            trackpadHealthCard
            eventMicroLogCard
        }
    }

    // MARK: - 1. Live Footprint Strip (Mach CPU %, RAM MB, Thermal) + 1-Click Copy Snapshot

    private var footprintAndCopyCard: some View {
        HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(snap.captureSourceLabel == "IDLE" ? palette.textDim.opacity(0.5) : palette.telemetryCyan)
                        .frame(width: 5.5, height: 5.5)
                    Text("LIVE TELEMETRY")
                        .font(palette.sectionLabelFont(8.4))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textPrimary)
                        .shadow(color: palette.glassTextShadow, radius: 1, y: 0.4)
                    Text(snap.captureSourceLabel)
                        .font(VibeFonts.mono(7.4, weight: .bold))
                        .foregroundStyle(snap.captureSourceLabel == "IDLE" ? palette.textDim : palette.telemetryCyan)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(palette.surfaceHi))
                        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.7))
                }

                HStack(spacing: 8) {
                    footprintDatum(label: "CPU", value: String(format: "%.1f%%", snap.footprint.cpuPercent))
                    footprintDatum(label: "RAM", value: String(format: "%.1f MB", snap.footprint.ramMB))
                    HStack(spacing: 3) {
                        Text("THERM")
                            .font(VibeFonts.mono(7.2, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                        Text(snap.footprint.thermalLabel.uppercased())
                            .font(VibeFonts.mono(7.4, weight: .bold))
                            .foregroundStyle(thermalColor(for: snap.footprint.thermalState))
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                controller.copyTelemetryDebugSnapshot()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: controller.telemetryCopiedFeedback ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 8.4, weight: .semibold))
                    Text(controller.telemetryCopiedFeedback ? "Copied" : "Snapshot")
                        .font(.system(size: 9.0, weight: .semibold))
                }
                .foregroundStyle(controller.telemetryCopiedFeedback ? palette.activeInk : palette.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .themedCapsulePill(
                    palette: palette,
                    selected: controller.telemetryCopiedFeedback,
                    interactive: true
                )
            }
            .buttonStyle(TactileSpringButtonStyle())
            .help("Copy full live telemetry & hardware health snapshot to clipboard")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7.5)
        .hardwareCard(palette: palette, cornerRadius: 10, highlight: snap.captureSourceLabel != "IDLE")
    }

    private func footprintDatum(label: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(VibeFonts.mono(7.2, weight: .semibold))
                .foregroundStyle(palette.textDim)
            Text(value)
                .font(VibeFonts.mono(8.0, weight: .bold))
                .foregroundStyle(palette.textPrimary)
                .shadow(color: palette.glassTextShadow, radius: 1, y: 0.4)
        }
    }

    private func thermalColor(for state: ProcessInfo.ThermalState) -> Color {
        switch state {
        case .nominal:  return palette.telemetryCyan
        case .fair:     return Color(red: 0.96, green: 0.78, blue: 0.28)
        case .serious:  return Color(red: 1.0, green: 0.52, blue: 0.22)
        case .critical: return Color(red: 1.0, green: 0.28, blue: 0.24)
        @unknown default: return palette.telemetryCyan
        }
    }

    // MARK: - 2. End-to-End Pipeline Latency Breakdown

    private var pipelineLatencyCard: some View {
        let capMs = snap.latency.captureHopMs
        let dspMs = snap.latency.dspAndMLMs
        let trigMs = snap.latency.triggerMs
        let totalSum = max(0.001, capMs + dspMs + trigMs)
        let capFrac = capMs > 0 ? max(0.14, min(0.76, capMs / totalSum)) : 0.0
        let dspFrac = dspMs > 0 ? max(0.12, min(0.50, dspMs / totalSum)) : 0.0
        let trigFrac = trigMs > 0 ? max(0.10, min(0.50, trigMs / totalSum)) : 0.0
        let normTotal = max(0.001, capFrac + dspFrac + trigFrac)
        let activePipeline = (capMs + dspMs + trigMs) > 0.001

        return VStack(alignment: .leading, spacing: 5.5) {
            HStack {
                Text("PIPELINE LATENCY")
                    .font(palette.sectionLabelFont(8.2))
                    .tracking(palette.sectionLabelTracking)
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Text(activePipeline
                    ? String(format: "COMPUTE %.2f MS", snap.latency.totalProcessingMs)
                    : "0.00 MS IDLE")
                    .font(VibeFonts.mono(8.2, weight: .bold))
                    .foregroundStyle(activePipeline ? palette.telemetryCyan : palette.textDim)
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                HStack(spacing: 1.5) {
                    if activePipeline {
                        if capFrac > 0 {
                            Capsule()
                                .fill(palette.textPrimary.opacity(0.45))
                                .frame(width: max(4, w * CGFloat(capFrac / normTotal) - 1))
                        }
                        if dspFrac > 0 {
                            Capsule()
                                .fill(palette.telemetryCyan)
                                .frame(width: max(4, w * CGFloat(dspFrac / normTotal) - 1))
                        }
                        if trigFrac > 0 {
                            Capsule()
                                .fill(palette.activeFill)
                                .frame(width: max(4, w * CGFloat(trigFrac / normTotal) - 1))
                        }
                    } else {
                        Capsule()
                            .fill(palette.surfaceHi)
                            .frame(width: w)
                    }
                }
            }
            .frame(height: 5)

            HStack(spacing: 0) {
                latencyLegend(dot: palette.textPrimary.opacity(0.55), title: "Capture", value: String(format: "%.1fms", capMs))
                Spacer(minLength: 4)
                latencyLegend(dot: palette.telemetryCyan, title: "DSP+ML", value: String(format: "%.2fms", dspMs))
                Spacer(minLength: 4)
                latencyLegend(dot: palette.activeFill, title: "Trigger", value: String(format: "%.2fms", trigMs))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .hardwareCard(palette: palette, cornerRadius: 9)
    }

    private func latencyLegend(dot: Color, title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(dot).frame(width: 4.5, height: 4.5)
            Text(title)
                .font(.system(size: 8.4, weight: .medium))
                .foregroundStyle(palette.textMuted)
            Text(value)
                .font(VibeFonts.mono(8.2, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
        }
    }

    // MARK: - 3. Dual Real-Time Sparklines: Haptics Engine & Lighting Engine

    private var engineSparklinesCard: some View {
        HStack(spacing: 6) {
            // Haptics Engine Rolling Latency + Cadence
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("HAPTICS")
                        .font(palette.sectionLabelFont(7.9))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(snap.haptics.measuredCadenceHz > 1
                        ? String(format: "%.0f HZ", snap.haptics.measuredCadenceHz)
                        : "IDLE")
                        .font(VibeFonts.mono(7.8, weight: .bold))
                        .foregroundStyle(snap.haptics.measuredCadenceHz > 1 ? palette.activeFill : palette.textDim)
                }

                TelemetrySparklineCanvas(
                    values: snap.hapticLatencyHistoryMs.map { Float(min(1.0, $0 / max(1.0, maxLatencyScale))) },
                    strokeColor: palette.activeFill,
                    fillColor: palette.activeFill.opacity(0.18),
                    baselineColor: palette.border.opacity(0.6)
                )
                .frame(height: 26)

                HStack {
                    Text(String(format: "%.2f ms", snap.haptics.lastActuateComputeMs))
                        .font(VibeFonts.mono(7.8, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    Text(snap.haptics.liveHz > 10 ? String(format: "%.0f Hz", snap.haptics.liveHz) : "0 Hz")
                        .font(VibeFonts.mono(7.6, weight: .medium))
                        .foregroundStyle(palette.textDim)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .hardwareCard(palette: palette, cornerRadius: 9, highlight: snap.haptics.liveLevel > 0.04)

            // Lighting Engine Rolling Modulation Curve + XPC Rate
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("LIGHTING")
                        .font(palette.sectionLabelFont(7.9))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(snap.light.xpcRateHz > 0.5
                        ? String(format: "%.0f HZ", snap.light.xpcRateHz)
                        : (snap.light.isOwning ? "HOLD" : "ALS"))
                        .font(VibeFonts.mono(7.8, weight: .bold))
                        .foregroundStyle(snap.light.isModulating ? palette.telemetryCyan : palette.textDim)
                }

                TelemetrySparklineCanvas(
                    values: snap.lightOutputHistory,
                    strokeColor: palette.telemetryCyan,
                    fillColor: palette.telemetryCyan.opacity(0.18),
                    baselineColor: palette.border.opacity(0.6)
                )
                .frame(height: 26)

                HStack {
                    Text(String(format: "%d%% OUT", Int((snap.light.liveLevel * 100).rounded())))
                        .font(VibeFonts.mono(7.8, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    Text(String(format: "%.0f%% COIL", snap.light.coalesceSavingsPercent))
                        .font(VibeFonts.mono(7.6, weight: .medium))
                        .foregroundStyle(palette.textDim)
                        .help("CoreBrightness XPC writes saved via hardware-interpolated coalescing")
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .hardwareCard(palette: palette, cornerRadius: 9, highlight: snap.light.isModulating)
        }
    }

    private var maxLatencyScale: Double {
        let peak = snap.hapticLatencyHistoryMs.max() ?? 0
        return max(1.0, peak * 1.25)
    }

    // MARK: - 4. Audio Analyzer (Real-Time Voice Separation + DSP Load)

    private var audioAnalyzerCard: some View {
        VStack(alignment: .leading, spacing: 5.5) {
            HStack(spacing: 6) {
                Text("AUDIO ANALYZER")
                    .font(palette.sectionLabelFont(8.2))
                    .tracking(palette.sectionLabelTracking)
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Text(String(format: "%.0fkHz · DSP %.2fms", snap.audio.sampleRateHz / 1000.0, snap.audio.avgDSPComputeMs))
                    .font(VibeFonts.mono(7.8, weight: .semibold))
                    .foregroundStyle(snap.audio.isSilent ? palette.textDim : palette.textPrimary)
            }

            HStack(spacing: 6) {
                voiceBar(label: "SUB", value: snap.audio.subBass, tint: palette.activeFill)
                voiceBar(label: "KICK", value: snap.audio.kickEnergy, tint: palette.activeFill)
                voiceBar(label: "RHY", value: snap.audio.rhythmEnergy, tint: palette.telemetryCyan)
                voiceBar(label: "VOC", value: snap.audio.vocalEnergy, tint: palette.telemetryCyan)
            }

            HStack(spacing: 8) {
                Text(snap.audio.beatBPM >= 60 && snap.audio.beatConfidence >= 0.35
                    ? String(format: "BPM %.0f (%.0f%%)", snap.audio.beatBPM, snap.audio.beatConfidence * 100)
                    : "BPM --")
                    .font(VibeFonts.mono(7.6, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Text(snap.audio.isSilent
                    ? "808 --"
                    : String(format: "808 %.0f Hz · Centroid %.0f Hz", snap.audio.melodic808Hz, snap.audio.bassCentroidHz))
                    .font(VibeFonts.mono(7.6, weight: .medium))
                    .foregroundStyle(palette.textDim)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .hardwareCard(palette: palette, cornerRadius: 9)
    }

    private func voiceBar(label: String, value: Float, tint: Color) -> some View {
        let clamped = CGFloat(max(0, min(1, value)))
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(VibeFonts.mono(7.3, weight: .bold))
                    .foregroundStyle(palette.textDim)
                Spacer()
                Text("\(Int((clamped * 100).rounded()))")
                    .font(VibeFonts.mono(7.3, weight: .semibold))
                    .foregroundStyle(clamped > 0.05 ? palette.textPrimary : palette.textDim)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.surfaceHi)
                    Capsule()
                        .fill(tint.opacity(0.35 + Double(clamped) * 0.65))
                        .frame(width: max(2, geo.size.width * clamped))
                        .animation(.easeOut(duration: 0.08), value: clamped)
                }
            }
            .frame(height: 4)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 5. Vibe Intelligence (TinyML) & Vibe Link Split Card

    private var intelligenceAndLinkCard: some View {
        HStack(alignment: .top, spacing: 6) {
            // Vibe Intelligence (TinyML 12->24->16->6)
            VStack(alignment: .leading, spacing: 4.5) {
                HStack {
                    Text("VIBE INTEL")
                        .font(palette.sectionLabelFont(7.9))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(snap.audio.tinyMLClass.shortBadge)
                        .font(VibeFonts.mono(7.4, weight: .bold))
                        .foregroundStyle(palette.activeInk)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(palette.telemetryCyan))
                }

                Text(snap.audio.tinyMLClass.title)
                    .font(.system(size: 9.6, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                GeometryReader { geo in
                    let conf = CGFloat(max(0, min(1, snap.audio.tinyMLConfidence)))
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.surfaceHi)
                        Capsule()
                            .fill(palette.telemetryCyan)
                            .frame(width: max(3, geo.size.width * conf))
                    }
                }
                .frame(height: 3.5)

                HStack {
                    Text(String(format: "%.0f%% conf", snap.audio.tinyMLConfidence * 100))
                        .font(VibeFonts.mono(7.4, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(String(format: "%.1f µs", snap.audio.tinyMLComputeUs))
                        .font(VibeFonts.mono(7.4, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hardwareCard(palette: palette, cornerRadius: 9)

            // Vibe Link Coordinator
            VStack(alignment: .leading, spacing: 4.5) {
                HStack {
                    Text("VIBE LINK")
                        .font(palette.sectionLabelFont(7.9))
                        .tracking(palette.sectionLabelTracking)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(snap.link.isBluetooth ? "BT SYNC" : "WIRED")
                        .font(VibeFonts.mono(7.4, weight: .bold))
                        .foregroundStyle(snap.link.isBluetooth ? palette.telemetryCyan : palette.textPrimary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(palette.surfaceHi))
                }

                HStack(spacing: 4) {
                    Text(snap.link.activeDelayMs > 0 ? "+\(snap.link.activeDelayMs) ms" : "0 ms")
                        .font(VibeFonts.mono(9.6, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    Text("RING \(snap.link.ringOccupancy)/\(snap.link.ringCapacity)")
                        .font(VibeFonts.mono(7.4, weight: .medium))
                        .foregroundStyle(palette.textDim)
                }

                HStack {
                    Text(String(format: "VELVET %.0f%%", snap.link.velvetFadeGain * 100))
                        .font(VibeFonts.mono(7.4, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(snap.link.selfEchoBlankActive ? "ECHO BLK" : "ECHO \(snap.link.selfEchoBlankCount)")
                        .font(VibeFonts.mono(7.3, weight: .semibold))
                        .foregroundStyle(snap.link.selfEchoBlankActive ? palette.activeFill : palette.textDim)
                }
                .padding(.top, 2)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hardwareCard(palette: palette, cornerRadius: 9)
        }
    }

    // MARK: - 6. Trackpad Health & Actuator Diagnostics + 1-Tap Calibrated Self-Test

    private var trackpadHealthCard: some View {
        VStack(alignment: .leading, spacing: 6.5) {
            HStack(spacing: 6) {
                Text("TRACKPAD HEALTH")
                    .font(palette.sectionLabelFont(8.2))
                    .tracking(palette.sectionLabelTracking)
                    .foregroundStyle(palette.textMuted)

                Text(snap.haptics.isAvailable
                    ? (snap.haptics.isBuiltInTrackpad ? "BUILT-IN" : "FORCE TOUCH")
                    : "OFFLINE")
                    .font(VibeFonts.mono(7.2, weight: .bold))
                    .foregroundStyle(snap.haptics.isAvailable ? palette.telemetryCyan : Color.red)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(palette.surfaceHi))

                Spacer()

                Button {
                    controller.runActuatorSelfTest()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: controller.actuatorSelfTestStage.isRunning ? "waveform.circle.fill" : "bolt.heart.fill")
                            .font(.system(size: 8.6, weight: .semibold))
                        Text(controller.actuatorSelfTestStage.isRunning ? "Sweeping..." : "Actuator Self-Test")
                            .font(.system(size: 8.8, weight: .semibold))
                    }
                    .foregroundStyle(palette.activeInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.8)
                    .themedCapsulePill(palette: palette, selected: true, interactive: true)
                }
                .buttonStyle(TactileSpringButtonStyle())
                .disabled(controller.actuatorSelfTestStage.isRunning)
                .help("Fire a calibrated Low -> Medium -> High pulse sweep on your Force Touch trackpad")
            }

            // 4 Real Hardware Metrics
            HStack(spacing: 5) {
                healthCell(
                    label: "CONSISTENCY",
                    value: String(format: "%.1f%%", snap.haptics.consistencyPercent),
                    sub: String(format: "±%.2fms", snap.haptics.frameJitterMs)
                )
                healthCell(
                    label: "DROPPED",
                    value: "\(snap.haptics.droppedFrameCount)",
                    sub: "err \(snap.haptics.playErrorCount)"
                )
                healthCell(
                    label: "DUTY LOAD",
                    value: String(format: "%.0f%%", snap.haptics.dutyCyclePercent),
                    sub: snap.haptics.thermalCritical ? "COOLING" : "NOMINAL"
                )
                healthCell(
                    label: "PULSES",
                    value: compactCount(snap.haptics.sessionPulseCount),
                    sub: "session"
                )
            }

            // Self-Test Live Sweep Status Strip
            switch controller.actuatorSelfTestStage {
            case .idle:
                EmptyView()
            case .running(let stepLabel, let progress):
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("SWEEP · \(stepLabel)")
                            .font(VibeFonts.mono(7.8, weight: .bold))
                            .foregroundStyle(palette.activeFill)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(VibeFonts.mono(7.6, weight: .semibold))
                            .foregroundStyle(palette.textMuted)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.surfaceHi)
                            Capsule()
                                .fill(palette.activeFill)
                                .frame(width: max(6, geo.size.width * CGFloat(progress)))
                                .animation(.easeOut(duration: 0.16), value: progress)
                        }
                    }
                    .frame(height: 3.5)
                }
            case .completed(let passed, let avgMs, let detail):
                HStack(spacing: 5) {
                    Image(systemName: passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 9.0, weight: .bold))
                        .foregroundStyle(passed ? palette.telemetryCyan : Color.red)
                    Text(passed ? "PASS" : "FAIL")
                        .font(VibeFonts.mono(8.0, weight: .bold))
                        .foregroundStyle(passed ? palette.telemetryCyan : Color.red)
                    Text(String(format: "%.2f ms avg · %@", avgMs, detail))
                        .font(VibeFonts.mono(7.8, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(palette.surfaceHi.opacity(0.65)))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7.5)
        .hardwareCard(palette: palette, cornerRadius: 9, highlight: controller.actuatorSelfTestStage.isRunning)
    }

    private func healthCell(label: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            Text(label)
                .font(VibeFonts.mono(6.6, weight: .semibold))
                .foregroundStyle(palette.textDim)
                .lineLimit(1)
            Text(value)
                .font(VibeFonts.mono(9.4, weight: .bold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(sub)
                .font(VibeFonts.mono(6.9, weight: .medium))
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(palette.surfaceHi.opacity(palette.theme == .liquidGlass ? 0.50 : 0.65))
        )
    }

    private func compactCount(_ count: UInt64) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    // MARK: - 7. Live Trigger Event Micro-Log

    private var eventMicroLogCard: some View {
        VStack(alignment: .leading, spacing: 4.5) {
            HStack {
                Text("LIVE TRIGGER MICRO-LOG")
                    .font(palette.sectionLabelFont(8.0))
                    .tracking(palette.sectionLabelTracking)
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Text("\(snap.recentEvents.count) LIVE")
                    .font(VibeFonts.mono(7.4, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }

            if snap.recentEvents.isEmpty {
                Text("Listening for real triggers — play audio, move on Draw, or tap Self-Test.")
                    .font(.system(size: 8.6, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .padding(.vertical, 3)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(snap.recentEvents.prefix(5)) { ev in
                        HStack(spacing: 5) {
                            Text(ev.engine)
                                .font(VibeFonts.mono(6.9, weight: .bold))
                                .foregroundStyle(eventEngineColor(ev.engine))
                                .frame(width: 38, alignment: .leading)
                            Text(ev.kind)
                                .font(VibeFonts.mono(7.4, weight: .bold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(width: 44, alignment: .leading)
                            Text(ev.detail)
                                .font(VibeFonts.mono(7.4, weight: .medium))
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(String(format: "%.2fms", ev.latencyMs))
                                .font(VibeFonts.mono(7.3, weight: .semibold))
                                .foregroundStyle(palette.textDim)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .hardwareCard(palette: palette, cornerRadius: 9)
    }

    private func eventEngineColor(_ engine: String) -> Color {
        switch engine {
        case "HAPTIC": return palette.activeFill
        case "LIGHT":  return palette.telemetryCyan
        case "TEST":   return palette.activeFill
        default:       return palette.textPrimary
        }
    }
}

// MARK: - Lightweight Real-Time Sparkline Canvas (Zero Layout Churn)

private struct TelemetrySparklineCanvas: View {
    let values: [Float]
    let strokeColor: Color
    let fillColor: Color
    let baselineColor: Color

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            guard w > 2, h > 2, values.count >= 2 else { return }

            // Subtle baseline
            var base = Path()
            base.move(to: CGPoint(x: 0, y: h - 1))
            base.addLine(to: CGPoint(x: w, y: h - 1))
            ctx.stroke(base, with: .color(baselineColor), lineWidth: 0.7)

            let stepX = w / CGFloat(values.count - 1)
            var linePath = Path()
            var fillPath = Path()

            for idx in 0..<values.count {
                let norm = CGFloat(max(0, min(1, values[idx])))
                let x = CGFloat(idx) * stepX
                let y = h - 2 - norm * (h - 4)
                if idx == 0 {
                    linePath.move(to: CGPoint(x: x, y: y))
                    fillPath.move(to: CGPoint(x: x, y: h - 1))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                } else {
                    linePath.addLine(to: CGPoint(x: x, y: y))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fillPath.addLine(to: CGPoint(x: w, y: h - 1))
            fillPath.closeSubpath()

            ctx.fill(fillPath, with: .color(fillColor))
            ctx.stroke(linePath, with: .color(strokeColor), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}
