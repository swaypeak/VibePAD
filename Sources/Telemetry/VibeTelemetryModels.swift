// VibeTelemetryModels.swift
// VibePAD V5 — Real-Time Live Telemetry, Trackpad Health Diagnostics, Mach Footprint Sampler & Debug Snapshot
//
// Architectural Mandate:
//   - ZERO fake or hardcoded metrics: every readout, graph point, latency split, and event log entry
//     comes strictly from live app instrumentation & macOS Mach kernel / ProcessInfo APIs.
//   - ZERO idle CPU: sampling and event capture run ONLY while the Telemetry tab is visible in the open
//     popover, dropping strictly to 0.0% CPU / 0 timers whenever closed or on another tab.

import AppKit
import Darwin
import Foundation
import QuartzCore

// MARK: - Per-Engine Real Telemetry Value Structs

struct AudioAnalyzerTelemetry: Sendable, Equatable {
    var avgDSPComputeMs: Double = 0
    var lastDSPComputeMs: Double = 0
    var captureIntervalMs: Double = 0
    var sampleRateHz: Double = 48_000
    var tinyMLClass: VibeSceneClass = .roomAmbience
    var tinyMLConfidence: Float = 0
    var tinyMLComputeUs: Double = 0
    var tinyMLInferenceCount: UInt64 = 0
    var subBass: Float = 0
    var kickEnergy: Float = 0
    var rhythmEnergy: Float = 0
    var vocalEnergy: Float = 0
    var vocalTonality: Float = 0
    var cinemaLFE: Float = 0
    var bassCentroidHz: Double = 0
    var melodic808Hz: Double = 0
    var beatBPM: Double = 0
    var beatConfidence: Float = 0
    var scene: AudioEnvironmentScene = .neutral
    var isSilent: Bool = true
}

struct VibeLinkTelemetry: Sendable, Equatable {
    var isBluetooth: Bool = false
    var deviceUID: String = "default"
    var halLatencyMs: Int = 0
    var userOffsetMs: Int = 0
    var activeDelayMs: Int = 0
    var ringOccupancy: Int = 0
    var ringCapacity: Int = DelayCompensator.capacity
    var velvetFadeGain: Float = 1.0
    var selfEchoBlankActive: Bool = false
    var selfEchoBlankCount: UInt64 = 0
    var interactiveFlashCount: UInt64 = 0
    var framesSynced: UInt64 = 0
}

struct VibeEngineHealthTelemetry: Sendable, Equatable {
    var isAvailable: Bool = false
    var isBuiltInTrackpad: Bool = false
    var motorDeviceID: UInt64 = 0
    var sessionPulseCount: UInt64 = 0
    var droppedFrameCount: UInt64 = 0
    var playErrorCount: UInt64 = 0
    var elidedSustainCount: UInt64 = 0
    var consistencyPercent: Float = 100.0
    var dutyCyclePercent: Float = 0.0
    var measuredCadenceHz: Double = 0.0
    var lastActuateComputeMs: Double = 0.0
    var avgFrameIntervalMs: Double = 0.0
    var frameJitterMs: Double = 0.0
    var liveHz: Double = 0.0
    var liveLevel: Float = 0.0
    var isDucked: Bool = false
    var thermalCritical: Bool = false
}

struct VibeLightTelemetry: Sendable, Equatable {
    var isAvailable: Bool = false
    var isOwning: Bool = false
    var isModulating: Bool = false
    var ambientSuppressed: Bool = false
    var liveLevel: Float = 0.0
    var userCeiling: Float = 0.75
    var lastFadeMs: Int32 = 0
    var lastXPCWriteMs: Double = 0.0
    var xpcWriteCount: UInt64 = 0
    var xpcCoalescedSkips: UInt64 = 0
    var transientSnapCount: UInt64 = 0
    var xpcRateHz: Double = 0.0
    var coalesceSavingsPercent: Float = 0.0
}

// MARK: - Actuator Self-Test State (Calibrated Low -> Med -> High Sweep)

enum ActuatorSelfTestStage: Equatable, Sendable {
    case idle
    case running(stepLabel: String, progress: Float)
    case completed(passed: Bool, avgLatencyMs: Double, detail: String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

// MARK: - Real Fired Trigger Micro-Log Event

struct TelemetryTriggerEvent: Identifiable, Sendable, Equatable {
    let id: UInt64
    let uptimeSec: Double
    let engine: String   // "HAPTIC", "LIGHT", "LINK", "TEST"
    let kind: String     // "KICK", "SNARE", "DROP", "VOCAL", "CLAP", "FLASH", "SWEEP", "MAC"
    let detail: String   // e.g. "68 Hz · 0.76" or "85% · 14ms"
    let latencyMs: Double
}

/// Lock-protected tiny ring buffer capturing real trigger events ONLY while the Telemetry tab is open.
final class TelemetryEventRing: @unchecked Sendable {
    static let capacity = 14
    private var lock = os_unfair_lock()
    private var buffer: [TelemetryTriggerEvent] = []
    private var nextID: UInt64 = 1

    func record(engine: String, kind: String, detail: String, latencyMs: Double, at now: Double = CACurrentMediaTime()) {
        os_unfair_lock_lock(&lock)
        let ev = TelemetryTriggerEvent(
            id: nextID,
            uptimeSec: now,
            engine: engine,
            kind: kind,
            detail: detail,
            latencyMs: max(0, latencyMs.isFinite ? latencyMs : 0)
        )
        nextID &+= 1
        buffer.append(ev)
        if buffer.count > Self.capacity {
            buffer.removeFirst(buffer.count - Self.capacity)
        }
        os_unfair_lock_unlock(&lock)
    }

    func recent(limit: Int = 6) -> [TelemetryTriggerEvent] {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return Array(buffer.suffix(limit).reversed())
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        buffer.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&lock)
    }
}

// MARK: - Real macOS Process Footprint Sampler (Mach task_info + ProcessInfo.thermalState)

struct SystemFootprintSample: Sendable, Equatable {
    var cpuPercent: Double = 0
    var ramMB: Double = 0
    var thermalState: ProcessInfo.ThermalState = .nominal

    var thermalLabel: String {
        switch thermalState {
        case .nominal:  return "Nominal"
        case .fair:     return "Fair"
        case .serious:  return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Nominal"
        }
    }
}

/// Measures actual VibePAD process CPU % and physical memory footprint (MB) directly from the Mach kernel.
/// Zero background threads — invoked on demand only when the Telemetry tab ticks.
final class VibeSystemFootprintSampler: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var prevWallTime: Double = 0
    private var prevTotalCPUTime: Double = 0
    private var hasBaseline = false

    func reset() {
        os_unfair_lock_lock(&lock)
        hasBaseline = false
        prevWallTime = 0
        prevTotalCPUTime = 0
        os_unfair_lock_unlock(&lock)
    }

    func sample(now: Double = CACurrentMediaTime()) -> SystemFootprintSample {
        let ramMB = Self.readProcessMemoryMB()
        let curCPUSec = Self.readProcessCPUTimeSeconds()
        let thermal = ProcessInfo.processInfo.thermalState

        os_unfair_lock_lock(&lock)
        var cpuPct = 0.0
        if hasBaseline {
            let wallDt = now - prevWallTime
            let cpuDt = max(0.0, curCPUSec - prevTotalCPUTime)
            if wallDt > 0.04 {
                cpuPct = min(400.0, (cpuDt / wallDt) * 100.0)
            }
        }
        prevWallTime = now
        prevTotalCPUTime = curCPUSec
        hasBaseline = true
        os_unfair_lock_unlock(&lock)

        return SystemFootprintSample(
            cpuPercent: cpuPct.isFinite ? cpuPct : 0,
            ramMB: ramMB.isFinite ? ramMB : 0,
            thermalState: thermal
        )
    }

    static func readProcessMemoryMB() -> Double {
        // Prefer TASK_VM_INFO phys_footprint (exact Activity Monitor "Memory" metric on macOS)
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmKR = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &vmCount)
            }
        }
        if vmKR == KERN_SUCCESS, vmInfo.phys_footprint > 0 {
            return Double(vmInfo.phys_footprint) / (1024.0 * 1024.0)
        }

        // Fallback to MACH_TASK_BASIC_INFO resident_size
        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let basicKR = withUnsafeMutablePointer(to: &basic) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        if basicKR == KERN_SUCCESS {
            return Double(basic.resident_size) / (1024.0 * 1024.0)
        }
        return 0
    }

    static func readProcessCPUTimeSeconds() -> Double {
        // Combine live threads (TASK_THREAD_TIMES_INFO) + terminated threads (MACH_TASK_BASIC_INFO)
        var totalSec = 0.0

        var live = task_thread_times_info_data_t()
        var liveCount = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<natural_t>.size)
        let liveKR = withUnsafeMutablePointer(to: &live) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(liveCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), intPtr, &liveCount)
            }
        }
        if liveKR == KERN_SUCCESS {
            totalSec += Double(live.user_time.seconds) + Double(live.user_time.microseconds) * 1e-6
            totalSec += Double(live.system_time.seconds) + Double(live.system_time.microseconds) * 1e-6
        }

        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let basicKR = withUnsafeMutablePointer(to: &basic) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        if basicKR == KERN_SUCCESS {
            totalSec += Double(basic.user_time.seconds) + Double(basic.user_time.microseconds) * 1e-6
            totalSec += Double(basic.system_time.seconds) + Double(basic.system_time.microseconds) * 1e-6
        }
        return totalSec
    }
}

// MARK: - Complete Live Telemetry Snapshot (Consumed by VibeTelemetryView + Copy Debug Snapshot)

struct PipelineLatencyBreakdown: Sendable, Equatable {
    var captureHopMs: Double = 0
    var dspAndMLMs: Double = 0
    var triggerMs: Double = 0

    var totalProcessingMs: Double {
        dspAndMLMs + triggerMs
    }

    var totalEndToEndMs: Double {
        captureHopMs + dspAndMLMs + triggerMs
    }
}

struct VibeTelemetrySnapshot: Sendable, Equatable {
    static let historyCapacity = 36

    var captureSourceLabel: String = "IDLE"
    var activePresetLabel: String = "Bass Only"
    var activeLightModeLabel: String = "Music Glow"
    var audio = AudioAnalyzerTelemetry()
    var link = VibeLinkTelemetry()
    var haptics = VibeEngineHealthTelemetry()
    var light = VibeLightTelemetry()
    var latency = PipelineLatencyBreakdown()
    var footprint = SystemFootprintSample()
    var recentEvents: [TelemetryTriggerEvent] = []

    // Rolling real-time waveform history buffers (0...1 normalized or raw ms)
    var hapticLatencyHistoryMs: [Double] = Array(repeating: 0, count: VibeTelemetrySnapshot.historyCapacity)
    var lightOutputHistory: [Float] = Array(repeating: 0, count: VibeTelemetrySnapshot.historyCapacity)
    var audioEnergyHistory: [Float] = Array(repeating: 0, count: VibeTelemetrySnapshot.historyCapacity)
    var dspLoadHistoryMs: [Double] = Array(repeating: 0, count: VibeTelemetrySnapshot.historyCapacity)

    static let idle = VibeTelemetrySnapshot()

    mutating func pushHistorySample(hapticMs: Double, lightLevel: Float, audioEnergy: Float, dspMs: Double) {
        hapticLatencyHistoryMs.append(max(0, hapticMs.isFinite ? hapticMs : 0))
        if hapticLatencyHistoryMs.count > Self.historyCapacity {
            hapticLatencyHistoryMs.removeFirst(hapticLatencyHistoryMs.count - Self.historyCapacity)
        }
        lightOutputHistory.append(vibeSanitizeFloat(lightLevel, min: 0, max: 1))
        if lightOutputHistory.count > Self.historyCapacity {
            lightOutputHistory.removeFirst(lightOutputHistory.count - Self.historyCapacity)
        }
        audioEnergyHistory.append(vibeSanitizeFloat(audioEnergy, min: 0, max: 1))
        if audioEnergyHistory.count > Self.historyCapacity {
            audioEnergyHistory.removeFirst(audioEnergyHistory.count - Self.historyCapacity)
        }
        dspLoadHistoryMs.append(max(0, dspMs.isFinite ? dspMs : 0))
        if dspLoadHistoryMs.count > Self.historyCapacity {
            dspLoadHistoryMs.removeFirst(dspLoadHistoryMs.count - Self.historyCapacity)
        }
    }

    /// Generates a clean, structured diagnostic snapshot for 1-click Copy Debug Snapshot.
    func formattedDebugSnapshot(selfTest: ActuatorSelfTestStage) -> String {
        let iso = ISO8601DateFormatter().string(from: Date())
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let selfTestStr: String = {
            switch selfTest {
            case .idle: return "idle"
            case .running(let step, _): return "running (\(step))"
            case .completed(let passed, let avgMs, let detail):
                return String(format: "%@ (%.2f ms · %@)", passed ? "PASS" : "FAIL", avgMs, detail)
            }
        }()

        var lines: [String] = [
            "=== VibePAD \(kVibePADVersionTag) (\(kVibePADVersionString)) Telemetry Debug Snapshot ===",
            "Timestamp: \(iso) | macOS: \(osVer)",
            String(format: "Footprint: CPU %.2f%% | RAM %.2f MB | Thermal: %@",
                   footprint.cpuPercent, footprint.ramMB, footprint.thermalLabel),
            "Active Modes: Source=\(captureSourceLabel) | Haptics=\(activePresetLabel) | Light=\(activeLightModeLabel)",
            "",
            "[Pipeline Latency Breakdown]",
            String(format: "  Capture Hop: %.2f ms | DSP+TinyML: %.3f ms | Trigger (Taptic+XPC): %.3f ms | Compute Total: %.3f ms",
                   latency.captureHopMs, latency.dspAndMLMs, latency.triggerMs, latency.totalProcessingMs),
            "",
            "[Vibe Intelligence (TinyML 12->24->16->6)]",
            String(format: "  Class: %@ (%.1f%%) | Inference: %.1f µs | Runs: %llu",
                   audio.tinyMLClass.title, audio.tinyMLConfidence * 100.0, audio.tinyMLComputeUs, audio.tinyMLInferenceCount),
            String(format: "  Scenes: DROP=%.2f GROOVE=%.2f VOCAL=%.2f CINEMA=%.2f BALLAD=%.2f",
                   audio.scene.dropWeight, audio.scene.grooveWeight, audio.scene.vocalFocusWeight,
                   audio.scene.cinemaActionWeight, audio.scene.balladWeight),
            "",
            "[Vibe Link]",
            String(format: "  Route: %@ (%@) | Delay: +%d ms (HAL %d ms, Offset %+d ms) | Ring: %d/%d | Velvet: %.0f%% | EchoBlanks: %llu | Flashes: %llu",
                   link.isBluetooth ? "Bluetooth" : "Wired", link.deviceUID,
                   link.activeDelayMs, link.halLatencyMs, link.userOffsetMs,
                   link.ringOccupancy, link.ringCapacity, link.velvetFadeGain * 100.0,
                   link.selfEchoBlankCount, link.interactiveFlashCount),
            "",
            "[Trackpad Health & Haptics Engine]",
            String(format: "  Motor: %@ (BuiltIn=%@, ID=%llu) | Cadence: %.1f Hz | Live: %.0f Hz @ %.2f/0.90",
                   haptics.isAvailable ? "READY" : "UNAVAILABLE",
                   haptics.isBuiltInTrackpad ? "yes" : "no", haptics.motorDeviceID,
                   haptics.measuredCadenceHz, haptics.liveHz, haptics.liveLevel),
            String(format: "  Consistency: %.1f%% (jitter %.2f ms) | Duty Cycle: %.1f%% | Pulses: %llu | Dropped/Skipped: %llu (HW Err: %llu, Elided: %llu)",
                   haptics.consistencyPercent, haptics.frameJitterMs, haptics.dutyCyclePercent,
                   haptics.sessionPulseCount, haptics.droppedFrameCount, haptics.playErrorCount, haptics.elidedSustainCount),
            "  Self-Test: \(selfTestStr)",
            "",
            "[Keyboard Lighting Engine]",
            String(format: "  Backlight: %@ | Modulating: %@ | Out: %.0f%% / %.0f%% | XPC: %.1f Hz (%.2f ms, %.0f%% coalesced) | Writes: %llu | Snaps: %llu",
                   light.isAvailable ? "READY" : "UNAVAILABLE",
                   light.isModulating ? "yes" : "no",
                   light.liveLevel * 100.0, light.userCeiling * 100.0,
                   light.xpcRateHz, light.lastXPCWriteMs, light.coalesceSavingsPercent,
                   light.xpcWriteCount, light.transientSnapCount),
            "",
            "[Audio Analyzer]",
            String(format: "  SR: %.0f Hz | DSP Avg: %.3f ms | BPM: %.1f (conf %.2f) | 808: %.1f Hz | Sub=%.2f Kick=%.2f Rhy=%.2f Voc=%.2f",
                   audio.sampleRateHz, audio.avgDSPComputeMs, audio.beatBPM, audio.beatConfidence,
                   audio.melodic808Hz, audio.subBass, audio.kickEnergy, audio.rhythmEnergy, audio.vocalEnergy)
        ]

        if !recentEvents.isEmpty {
            lines.append("")
            lines.append("[Recent Trigger Micro-Log]")
            for ev in recentEvents.prefix(6) {
                lines.append(String(format: "  [%@] %@ · %@ (%.2f ms)", ev.engine, ev.kind, ev.detail, ev.latencyMs))
            }
        }
        return lines.joined(separator: "\n")
    }
}
