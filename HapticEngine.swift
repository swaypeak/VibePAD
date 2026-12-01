// HapticEngine.swift
// VibePAD — Native Force Touch Trackpad Haptic Engine, Warm Vocal Formant Synth,
// Multi-Finger Draw Synth, and 4-Finger Tap Gesture Detector.
//
// MultitouchSupport.framework dynamic bridge adapted from os6/nospeaker (MIT License).
// Enforces strict hardware safety caps (hardMaxLevel <= 0.90, normalized amplitudes = 1.0,
// safe pulse durations, click/drag ducking, and clean teardown).

import AppKit
import Darwin
import Foundation
import IOKit
import QuartzCore

// MARK: - Feel Presets

enum FeelPreset: String, CaseIterable, Identifiable {
    case bassOnly   = "bassOnly"
    case rhythm     = "rhythm"
    case rhythmBass = "rhythmBass"
    case lyrics     = "lyrics"
    case fullSong   = "fullSong"
    case subtle     = "subtle"

    var id: String { rawValue }

    /// Migrates legacy `"lyricFeel"` saved values seamlessly to `.lyrics`.
    static func fromStored(_ raw: String?) -> FeelPreset {
        guard let raw else { return .bassOnly }
        if raw == "lyricFeel" { return .lyrics }
        return FeelPreset(rawValue: raw) ?? .bassOnly
    }

    var title: String {
        switch self {
        case .bassOnly:   return "Bass Only"
        case .rhythm:     return "Rhythm"
        case .rhythmBass: return "Rhythm + Bass"
        case .lyrics:     return "Lyrics"
        case .fullSong:   return "Full Song"
        case .subtle:     return "Subtle"
        }
    }

    var subtitle: String {
        switch self {
        case .bassOnly:   return "Deep kicks & 808s"
        case .rhythm:     return "Broader beat pocket"
        case .rhythmBass: return "Deep bass + crisp groove"
        case .lyrics:     return "Warm humming vocals only"
        case .fullSong:   return "Lyrics + bass + beat"
        case .subtle:     return "Soft background pulse"
        }
    }

    /// Maximum safe actuator output ceiling for this preset (strictly <= 0.90).
    var maxStrengthCap: Float {
        switch self {
        case .bassOnly:   return 0.88
        case .rhythm:     return 0.82
        case .rhythmBass: return 0.88
        case .lyrics:     return 0.78
        case .fullSong:   return 0.86
        case .subtle:     return 0.52
        }
    }

    /// Whether AudioAnalyzer should compute stereo Mid/Side vocal formant extraction.
    var needsVocalDSP: Bool {
        self == .lyrics || self == .fullSong
    }

    /// Whether this preset uses warm compressed vocal formants (up to ~1.4 kHz) vs pure 60–215 Hz tactile.
    var usesVocalFormants: Bool {
        self == .lyrics || self == .fullSong
    }
}

// MARK: - Tactile Frame (Audio DSP -> Haptic Engine)

struct TactileFrame {
    var subBass: Float = 0           // 28–86 Hz sustained energy (0...1)
    var kickEnergy: Float = 0        // 86–175 Hz punch energy (0...1)
    var rhythmEnergy: Float = 0      // 175–420 Hz snare/clap body (0...1)
    var kickOnset: Float = 0         // Kick transient impulse (0...1)
    var rhythmOnset: Float = 0       // Percussive rhythm impulse (0...1)
    var bassCentroidHz: Double = 78  // Musical low-end centroid

    // Live vocal formant & syllabic cadence fields (populated in Lyrics & Full Song)
    var vocalEnergy: Float = 0       // Isolated center-vocal energy (0...1)
    var syllableOnset: Float = 0     // Syllabic / word-start impulse (0...1)
    var vocalTonality: Float = 0     // Harmonicity / vocal confidence (0...1)
    var f1Hz: Double = 460           // Extracted 1st vocal formant (280–950 Hz)
    var f2Hz: Double = 1450          // Extracted 2nd vocal formant (850–2900 Hz)
    var f1Amp: Float = 0.65          // Relative F1 strength
    var f2Amp: Float = 0.35          // Relative F2 strength

    var spectrum: [Float] = Array(repeating: 0, count: 21)
    var isSilent: Bool = true
}

// MARK: - Draw Mode Telemetry (Multi-Finger Touch -> UI)

struct DrawTelemetry {
    var activeFingers: Int = 0
    var outputLevel: Float = 0
    var frequencyHz: Double = 0
    var spectrum: [Float] = Array(repeating: 0, count: 21)
}

// MARK: - Zero-Allocation Fixed-Capacity Touch Tracking Structs

private struct FingerSlot {
    var active: Bool = false
    var identifier: Int32 = 0
    var x: Float = 0
    var y: Float = 0
    var size: Float = 0
    var speed: Float = 0
    var lastSeen: CFTimeInterval = 0
}

private struct TapAnchorSlot {
    var used: Bool = false
    var identifier: Int32 = 0
    var startX: Float = 0
    var startY: Float = 0
}

// MARK: - Thread-Safe Registry for C MultitouchSupport Callback

private final class TouchCallbackRegistry: @unchecked Sendable {
    static let shared = TouchCallbackRegistry()
    private var lock = os_unfair_lock()
    private weak var engine: HapticEngine?

    func register(_ engine: HapticEngine) {
        os_unfair_lock_lock(&lock)
        self.engine = engine
        os_unfair_lock_unlock(&lock)
    }

    func unregister(_ engine: HapticEngine) {
        os_unfair_lock_lock(&lock)
        if self.engine === engine { self.engine = nil }
        os_unfair_lock_unlock(&lock)
    }

    var current: HapticEngine? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return engine
    }
}

// MARK: - MultitouchSupport Haptic Engine

final class HapticEngine: @unchecked Sendable {

    // Private MultitouchSupport C function signatures (adapted directly from nospeaker.swift)
    private typealias CreateList       = @convention(c) () -> Unmanaged<CFArray>?
    private typealias GetID            = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias IsBuiltIn        = @convention(c) (UnsafeMutableRawPointer) -> Bool
    private typealias ActuatorCreate   = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias ActuatorOpen     = @convention(c) (CFTypeRef) -> Int32
    private typealias ActuatorClose    = @convention(c) (CFTypeRef) -> Int32
    private typealias ActuationCreate  = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    private typealias ActuationPlay    = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32
    private typealias FrameCallback    = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias RegisterCallback = @convention(c) (UnsafeMutableRawPointer, FrameCallback) -> Void
    private typealias DeviceStart      = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias DeviceStop       = @convention(c) (UnsafeMutableRawPointer) -> Void

    private let frameworkHandle: UnsafeMutableRawPointer?
    private let mtCreateList: CreateList?
    private let mtGetID: GetID?
    private let mtIsBuiltIn: IsBuiltIn?
    private let mtActuatorCreate: ActuatorCreate?
    private let mtActuatorOpen: ActuatorOpen?
    private let mtActuatorClose: ActuatorClose?
    private let mtActuationCreate: ActuationCreate?
    private let mtActuationPlay: ActuationPlay?
    private let mtRegisterCallback: RegisterCallback?
    private let mtUnregisterCallback: RegisterCallback?
    private let mtDeviceStart: DeviceStart?
    private let mtDeviceStop: DeviceStop?

    // Hard hardware safety invariants: never overdrive the Force Touch Taptic Engine.
    private let hardMaxLevel: Float = 0.90
    private let minTactileHz: Double = 60.0
    private let maxTactileHz: Double = 215.0    // Strict silent tactile cap for bass/rhythm/subtle/draw
    private let maxFormantHz: Double = 1400.0   // Warm musical formant cap for Lyrics & Full Song (never >2 kHz screech)
    private let minPulseMs: Double = 8.0
    private let maxPulseMs: Double = 40.0

    private var lock = os_unfair_lock()
    private var motor: CFTypeRef?
    private var motorPointer: UnsafeMutableRawPointer?
    private var motorDeviceID: UInt64 = 0
    private var deviceList: CFArray?
    private(set) var isBuiltInTrackpad: Bool = false
    private(set) var statusMessage: String?

    // Music mode tactile & vocal envelopes
    private var kickEnvelope: Float = 0
    private var rhythmEnvelope: Float = 0
    private var subEnvelope: Float = 0
    private var vocalEnvelope: Float = 0
    private var syllableEnvelope: Float = 0
    private var kickPitchPhase: Double = 0
    private var smoothMappedF1: Double = 220.0
    private var smoothMappedF2: Double = 720.0

    // Click/drag ducking & Velvet Fade-In state
    private var duckGain: Float = 1.0
    private var duckUntilTime: CFTimeInterval = 0
    private var pointerPressed: Bool = false
    private var velvetFadeInEnabled: Bool = true
    private var fadeInProgress: Float = 1.0
    private var silenceStartTime: CFTimeInterval = 0
    private var wasFrameSilent: Bool = true

    // Live telemetry
    private var _lastFrequencyHz: Double = 0
    private var _lastOutputLevel: Float = 0
    private var _isDucked: Bool = false

    // Mouse / Force Touch click-and-drag monitors
    private var globalMonitor: Any?
    private var localMonitor: Any?

    // MARK: Shared MultitouchSupport Stream State (Draw Mode + 4-Finger Tap)
    private var mtCallbacksRegistered: Bool = false
    private var mtRegisteredDevices: [UnsafeMutableRawPointer] = []

    // Draw Mode state
    private var drawModeActive: Bool = false
    private var drawIntensity: Float = 0.72
    private var fingerSlots: [FingerSlot] = Array(repeating: FingerSlot(), count: 10)
    private var lastMTFrameTime: CFTimeInterval = 0
    private var lastPointerDrawLoc: NSPoint?
    private var lastPointerDrawTime: CFTimeInterval = 0
    private var pointerDrawSpeed: Float = 0
    private var pointerDrawNormX: Float = 0.5
    private var drawStrokeDistance: Double = 0
    private var drawSmoothSpeed: Float = 0
    private var drawLastActivityTime: CFTimeInterval = 0
    private var drawVisualBars: [Float] = Array(repeating: 0, count: 21)

    private let drawQueue = DispatchQueue(label: "com.vibepad.draw", qos: .userInteractive)
    private var drawTimer: DispatchSourceTimer?
    private var drawTimerRunning: Bool = false
    private var drawPointerMonitorGlobal: Any?
    private var drawPointerMonitorLocal: Any?

    // 4-Finger Tap Gesture state (zero allocations, zero timers)
    private var fourFingerTapEnabled: Bool = false
    private var tapGestureActive: Bool = false
    private var tapInvalidated: Bool = false
    private var tapStartTime: CFTimeInterval = 0
    private var tapMaxFingers: Int = 0
    private var tapLastFireTime: CFTimeInterval = 0
    private var tapAnchors: [TapAnchorSlot] = Array(repeating: TapAnchorSlot(), count: 5)

    var onDrawTelemetry: ((DrawTelemetry) -> Void)?
    var onFourFingerTap: (() -> Void)?

    // C-compatible MultitouchSupport contact frame callback (zero heap allocations)
    private static let mtFrameCallback: FrameCallback = { _, data, count, _, _ in
        TouchCallbackRegistry.shared.current?.ingestMultitouchFrame(data: data, count: Int(count))
        return 0
    }

    var isAvailable: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return motorPointer != nil
    }

    var liveTelemetry: (hz: Double, level: Float, ducked: Bool) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return (_lastFrequencyHz, _lastOutputLevel, _isDucked)
    }

    init() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        let handle = dlopen(path, RTLD_NOW)
        self.frameworkHandle = handle

        func loadSym<T>(_ name: String, _: T.Type) -> T? {
            guard let handle, let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        self.mtCreateList         = loadSym("MTDeviceCreateList", CreateList.self)
        self.mtGetID              = loadSym("MTDeviceGetDeviceID", GetID.self)
        self.mtIsBuiltIn          = loadSym("MTDeviceIsBuiltIn", IsBuiltIn.self)
        self.mtActuatorCreate     = loadSym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
        self.mtActuatorOpen       = loadSym("MTActuatorOpen", ActuatorOpen.self)
        self.mtActuatorClose      = loadSym("MTActuatorClose", ActuatorClose.self)
        self.mtActuationCreate    = loadSym("MTActuationCreateFromDictionary", ActuationCreate.self)
        self.mtActuationPlay      = loadSym("MTActuationActuate", ActuationPlay.self)
        self.mtRegisterCallback   = loadSym("MTRegisterContactFrameCallback", RegisterCallback.self)
        self.mtUnregisterCallback = loadSym("MTUnregisterContactFrameCallback", RegisterCallback.self)
        self.mtDeviceStart        = loadSym("MTDeviceStart", DeviceStart.self)
        self.mtDeviceStop         = loadSym("MTDeviceStop", DeviceStop.self)

        _ = openMotor()
        installClickDuckMonitors()
    }

    deinit {
        setFourFingerTapEnabled(false)
        stopDrawMode()
        removeClickDuckMonitors()
        closeMotor()
    }

    // MARK: - Device Management

    @discardableResult
    func openMotor() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if motorPointer != nil { return true }

        guard let mtCreateList,
              let mtGetID,
              let mtActuatorCreate,
              let mtActuatorOpen,
              mtActuationCreate != nil,
              mtActuationPlay != nil else {
            statusMessage = "MultitouchSupport unavailable on this macOS build."
            return false
        }

        guard let list = mtCreateList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
            statusMessage = "No Force Touch trackpad detected."
            return false
        }

        deviceList = list
        var candidates: [(id: UInt64, builtIn: Bool)] = []
        for idx in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, idx) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var devID: UInt64 = 0
            if mtGetID(dev, &devID) == 0 {
                let builtIn = mtIsBuiltIn?(dev) ?? false
                candidates.append((devID, builtIn))
            }
        }

        // Prefer built-in MacBook trackpad, then fall back to external Magic Trackpad 2+
        for dev in candidates.sorted(by: { $0.builtIn && !$1.builtIn }) {
            if let ref = mtActuatorCreate(dev.id)?.takeRetainedValue(), mtActuatorOpen(ref) == 0 {
                motor = ref
                motorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
                motorDeviceID = dev.id
                isBuiltInTrackpad = dev.builtIn
                statusMessage = nil
                return true
            }
        }

        statusMessage = "Trackpad found, but no Force Touch motor available."
        return false
    }

    func closeMotor() {
        setFourFingerTapEnabled(false)
        stopDrawMode()
        reconcileMultitouchSubscription()

        os_unfair_lock_lock(&lock)
        let ref = motor
        motor = nil
        motorPointer = nil
        motorDeviceID = 0
        _lastFrequencyHz = 0
        _lastOutputLevel = 0
        os_unfair_lock_unlock(&lock)

        if let ref {
            _ = mtActuatorClose?(ref)
        }
    }

    func resetEnvelopes() {
        os_unfair_lock_lock(&lock)
        kickEnvelope = 0
        rhythmEnvelope = 0
        subEnvelope = 0
        vocalEnvelope = 0
        syllableEnvelope = 0
        kickPitchPhase = 0
        wasFrameSilent = true
        silenceStartTime = CACurrentMediaTime()
        fadeInProgress = velvetFadeInEnabled ? 0.0 : 1.0
        _lastFrequencyHz = 0
        _lastOutputLevel = 0
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Velvet Fade-In Control

    func setVelvetFadeInEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        velvetFadeInEnabled = enabled
        if !enabled {
            fadeInProgress = 1.0
        }
        os_unfair_lock_unlock(&lock)
    }

    func triggerVelvetFadeIn() {
        os_unfair_lock_lock(&lock)
        fadeInProgress = velvetFadeInEnabled ? 0.0 : 1.0
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Auto-Duck on Click / Drag (Bypassed ONLY During Draw Mode)

    private func installClickDuckMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseDragged, .leftMouseUp,
            .rightMouseDown, .rightMouseDragged, .rightMouseUp,
            .otherMouseDown, .otherMouseDragged, .otherMouseUp,
            .pressure
        ]

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handlePointerEvent(event)
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handlePointerEvent(event)
            return event
        }
    }

    private func removeClickDuckMonitors() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func handlePointerEvent(_ event: NSEvent) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        // A hard click invalidates any in-progress 4-finger tap gesture
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            tapInvalidated = true
        }

        // Bypass click/drag ducking strictly while Draw mode is active
        if drawModeActive {
            _isDucked = false
            return
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            pointerPressed = true
            duckUntilTime = max(duckUntilTime, now + 0.30)
            duckGain = 0
            _isDucked = true

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            pointerPressed = true
            duckUntilTime = max(duckUntilTime, now + 0.28)
            duckGain = 0
            _isDucked = true

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            pointerPressed = false
            duckUntilTime = max(duckUntilTime, now + 0.26)

        case .pressure:
            if event.stage > 0 || event.pressure > 0.08 {
                duckUntilTime = max(duckUntilTime, now + 0.28)
                duckGain = 0
                _isDucked = true
            }

        default:
            break
        }
    }

    // MARK: - Perceptual Tactile Intensity Curve

    /// Maps the 0...1 UI intensity slider through a vibrotactile psychophysical curve:
    /// - True 0 at 0%
    /// - Concave gamma curve (u^0.66) + transient sharpening + dead-zone lift so 15%–45% stays crisp
    /// - Smoothly applies Velvet Fade-In & click/drag ducking while strictly capping at hardMaxLevel (0.90)
    private func applyPerceptualCurve(
        rawStrength: Float,
        transientEnergy: Float,
        presetCap: Float,
        userIntensity: Float,
        envelopeGain: Float
    ) -> Float {
        let u = max(0.0, min(1.0, userIntensity))
        guard u > 0.005, rawStrength > 0.032, envelopeGain > 0.005 else { return 0.0 }

        let perceptualGain: Float = 0.20 + 0.80 * powf(u, 0.66)
        let lowRangeFactor = max(0.0, 1.0 - (u / 0.55))
        let transientBoost: Float = 1.0 + lowRangeFactor * 0.44 * min(1.0, transientEnergy * 1.25)

        let shapedStrength = min(1.0, rawStrength * transientBoost)
        let scaled = shapedStrength * presetCap * perceptualGain

        let activityFactor = min(1.0, (rawStrength - 0.032) * 2.8)
        let minFloor = (0.095 + 0.055 * min(1.0, u * 3.5)) * activityFactor * (0.65 + 0.35 * transientEnergy)

        let lifted = max(scaled, minFloor)
        return min(hardMaxLevel, lifted * envelopeGain)
    }

    // MARK: - Warm Musical Formant Frequency Compression (Lyrics & Full Song)

    /// Compresses extracted human vowel formants (F1: 280–950 Hz, F2: 850–2900 Hz) logarithmically
    /// into a warm, musical, electronic-beat sweet spot:
    /// - Warm F1 hum: 125–420 Hz
    /// - Soft F2 vowel shaping: 430–1,280 Hz (always clear vowel contrast, never >2 kHz screech)
    private func mapWarmVocalFormants(rawF1: Double, rawF2: Double) -> (f1: Double, f2: Double) {
        let clampedF1 = max(280.0, min(950.0, rawF1))
        let normF1 = (log2(clampedF1) - log2(280.0)) / (log2(950.0) - log2(280.0))
        let targetF1 = 125.0 + normF1 * 295.0 // 125–420 Hz warm humming register

        let clampedF2 = max(850.0, min(2900.0, rawF2))
        let normF2 = (log2(clampedF2) - log2(850.0)) / (log2(2900.0) - log2(850.0))
        let targetF2 = max(targetF1 + 190.0, 430.0 + normF2 * 850.0) // 430–1,280 Hz velvety articulation

        // Smooth glide so vowels morph musically without robotic stepping
        smoothMappedF1 += (targetF1 - smoothMappedF1) * 0.38
        smoothMappedF2 += (min(1280.0, targetF2) - smoothMappedF2) * 0.38
        return (smoothMappedF1, smoothMappedF2)
    }

    // MARK: - Musical Tactile & Vocal Formant Synthesis (All 6 Presets)

    /// Called at ~62.5 Hz (every 16 ms) while music audio is active.
    func processTick(frame: TactileFrame, preset: FeelPreset, userIntensity: Float, dt: Float = 0.016) {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        if drawModeActive {
            os_unfair_lock_unlock(&lock)
            return
        }

        let ptr = motorPointer
        let activelyDucked = pointerPressed || (now < duckUntilTime)
        _isDucked = activelyDucked

        if activelyDucked {
            duckGain = 0.0
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        } else {
            duckGain = min(1.0, duckGain + dt / 0.14)
        }

        if frame.isSilent || userIntensity <= 0.005 {
            if !wasFrameSilent {
                wasFrameSilent = true
                silenceStartTime = now
            }
            kickEnvelope *= 0.72
            rhythmEnvelope *= 0.65
            subEnvelope *= 0.75
            vocalEnvelope *= 0.74
            syllableEnvelope *= 0.65
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        // Trigger Velvet Fade-In smoothly whenever audio resumes after >= 0.45 s of silence
        if wasFrameSilent {
            wasFrameSilent = false
            if velvetFadeInEnabled && (now - silenceStartTime) >= 0.45 {
                fadeInProgress = 0.0
            }
        }

        // Advance Velvet Fade-In (~350 ms ease-out curve)
        let velvetGain: Float
        if velvetFadeInEnabled && fadeInProgress < 1.0 {
            fadeInProgress = min(1.0, fadeInProgress + dt / 0.35)
            velvetGain = 1.0 - powf(1.0 - fadeInProgress, 2.4)
        } else {
            velvetGain = 1.0
        }

        // 1. Sculpted musical & vocal envelopes
        if frame.kickOnset > kickEnvelope {
            kickEnvelope = min(1.0, frame.kickOnset)
            kickPitchPhase = 0.0
        } else {
            kickEnvelope *= expf(-dt / 0.044)
            kickPitchPhase += Double(dt)
        }

        if frame.rhythmOnset > rhythmEnvelope {
            rhythmEnvelope = min(1.0, frame.rhythmOnset)
        } else {
            rhythmEnvelope *= expf(-dt / 0.024)
        }

        let subTarget = powf(max(0, min(1, frame.subBass)), 1.22)
        let subCoeff = subTarget > subEnvelope ? (1.0 - expf(-dt / 0.016)) : (1.0 - expf(-dt / 0.070))
        subEnvelope += (subTarget - subEnvelope) * subCoeff

        // Vocal syllable envelope: fast clean word-start attack (~14 ms), velvety phrase release (~78 ms)
        let vocalGateTarget: Float = frame.vocalEnergy > 0.08 ? powf(min(1.0, frame.vocalEnergy), 1.06) : 0.0
        let vocalCoeff = vocalGateTarget > vocalEnvelope ? (1.0 - expf(-dt / 0.014)) : (1.0 - expf(-dt / 0.078))
        vocalEnvelope += (vocalGateTarget - vocalEnvelope) * vocalCoeff

        if frame.syllableOnset > syllableEnvelope {
            syllableEnvelope = min(1.0, frame.syllableOnset)
        } else {
            syllableEnvelope *= expf(-dt / 0.038)
        }

        // 2. Low-end pitch mapping (60–215 Hz tactile range)
        let normalizedBassPitch = max(0.0, min(1.0, (frame.bassCentroidHz - 38.0) / 115.0))
        let bodyHz = 62.0 + normalizedBassPitch * 38.0
        let lowResonanceLift = Double(max(0.0, 1.0 - userIntensity / 0.45)) * 14.0
        let kickHz = 66.0 + 76.0 * exp(-kickPitchPhase / 0.022) + lowResonanceLift

        // 3. Preset synthesis
        var tones: [(hz: Double, amp: Double)] = []
        var rawStrength: Float = 0.0
        var transientEnergy: Float = 0.0
        var displayHz: Double = bodyHz
        var pulseDurationMs: Double = 18.5
        let allowFormants = preset.usesVocalFormants

        switch preset {
        case .bassOnly:
            let kickWeight = kickEnvelope * 0.94 + powf(frame.kickEnergy, 1.38) * 0.30
            let subWeight  = subEnvelope * 0.86
            rawStrength = min(1.0, max(subWeight, kickWeight) * 0.80 + min(subWeight, kickWeight) * 0.28)
            transientEnergy = kickEnvelope

            let clampedKickHz = min(142.0, max(62.0, kickHz * 0.92))
            if kickEnvelope > 0.12 {
                tones = [
                    (hz: clampedKickHz, amp: Double(0.64 + kickEnvelope * 0.36)),
                    (hz: bodyHz, amp: Double(0.36 + subEnvelope * 0.42))
                ]
                displayHz = clampedKickHz
            } else {
                tones = [
                    (hz: bodyHz, amp: 0.78),
                    (hz: min(145.0, bodyHz * 1.5), amp: 0.22)
                ]
                displayHz = bodyHz
            }

        case .rhythm:
            let kickPart  = kickEnvelope * 0.90 + frame.kickEnergy * 0.24
            let subPart   = subEnvelope * 0.48
            let snarePart = rhythmEnvelope * 0.82 + powf(frame.rhythmEnergy, 1.48) * 0.22
            rawStrength = min(1.0, max(kickPart, max(subPart, snarePart)) * 0.84 + subPart * 0.16)
            transientEnergy = max(kickEnvelope, rhythmEnvelope)

            let snareHz = 170.0 + Double(min(1.0, frame.rhythmEnergy)) * 34.0
            if rhythmEnvelope > kickEnvelope * 0.85 && rhythmEnvelope > 0.16 {
                tones = [
                    (hz: snareHz, amp: 0.72),
                    (hz: max(74.0, bodyHz), amp: 0.28)
                ]
                displayHz = snareHz
                pulseDurationMs = 14.5
            } else if kickEnvelope > 0.12 {
                tones = [
                    (hz: kickHz, amp: 0.74),
                    (hz: bodyHz, amp: 0.26)
                ]
                displayHz = kickHz
            } else {
                tones = [(hz: max(68.0, bodyHz * 1.08), amp: 1.0)]
                displayHz = max(68.0, bodyHz * 1.08)
            }

        case .rhythmBass:
            let deepWeight   = max(kickEnvelope * 0.96, subEnvelope * 0.84) + frame.kickEnergy * 0.16
            let grooveWeight = rhythmEnvelope * 0.86 + powf(frame.rhythmEnergy, 1.42) * 0.20
            rawStrength = min(1.0, max(deepWeight, grooveWeight) * 0.80 + min(deepWeight, grooveWeight) * 0.28)
            transientEnergy = max(kickEnvelope, rhythmEnvelope * 0.92)

            let snareHz = 176.0 + Double(min(1.0, frame.rhythmEnergy)) * 30.0
            let deepAnchorHz = kickEnvelope > 0.14 ? min(134.0, kickHz * 0.92) : bodyHz

            if rhythmEnvelope > 0.16 && (subEnvelope > 0.16 || kickEnvelope > 0.14) {
                tones = [
                    (hz: deepAnchorHz, amp: Double(0.48 + max(kickEnvelope, subEnvelope) * 0.22)),
                    (hz: snareHz, amp: Double(0.44 + rhythmEnvelope * 0.26))
                ]
                displayHz = (rhythmEnvelope > kickEnvelope) ? snareHz : deepAnchorHz
                pulseDurationMs = 15.5
            } else if rhythmEnvelope > 0.16 {
                tones = [
                    (hz: snareHz, amp: 0.70),
                    (hz: max(66.0, bodyHz), amp: 0.30)
                ]
                displayHz = snareHz
                pulseDurationMs = 14.5
            } else if kickEnvelope > 0.12 {
                tones = [
                    (hz: deepAnchorHz, amp: 0.70),
                    (hz: bodyHz, amp: 0.30)
                ]
                displayHz = deepAnchorHz
                pulseDurationMs = 19.0
            } else {
                tones = [
                    (hz: bodyHz, amp: 0.74),
                    (hz: min(148.0, bodyHz * 1.55), amp: 0.26)
                ]
                displayHz = bodyHz
                pulseDurationMs = 19.0
            }

        case .lyrics:
            // STRICTLY VOCALS ONLY (zero kick, bass, or drum bleed):
            // Warm electronic-beat hum + compressed F1 (125–420 Hz) + soft F2 (430–1,280 Hz) word articulation.
            let vocalActive = vocalEnvelope > 0.055 || syllableEnvelope > 0.10
            if !vocalActive {
                rawStrength = 0
                displayHz = 0
            } else {
                let (warmF1, softF2) = mapWarmVocalFormants(rawF1: frame.f1Hz, rawF2: frame.f2Hz)
                // Warm sub-harmonic electronic-beat hum beneath each word start
                let warmBeatHumHz = max(92.0, min(195.0, warmF1 * 0.5))

                // Relative F1 vs F2 weighting shaped gently so vowels sound articulated yet warm & never harsh
                let f1Weight = Double(max(0.32, frame.f1Amp * 0.65))
                let f2Weight = Double(max(0.18, min(0.46, frame.f2Amp * 0.52 * (0.65 + 0.35 * frame.vocalTonality))))
                let humWeight = Double(0.24 + syllableEnvelope * 0.26)

                tones = [
                    (hz: warmBeatHumHz, amp: humWeight),
                    (hz: warmF1, amp: f1Weight),
                    (hz: softF2, amp: f2Weight)
                ]

                rawStrength = min(1.0, vocalEnvelope * 0.80 + syllableEnvelope * 0.34)
                transientEnergy = syllableEnvelope
                displayHz = warmF1
                // Slightly crisp articulation on syllable starts, velvety overlap on sustained notes
                pulseDurationMs = syllableEnvelope > 0.24 ? 15.5 : 19.0
            }

        case .fullSong:
            // WHOLE SONG TOGETHER: Deep sub/kick foundation + crisp rhythm + warm F1/F2 vocal articulation
            let (warmF1, softF2) = mapWarmVocalFormants(rawF1: frame.f1Hz, rawF2: frame.f2Hz)
            let bassPart   = max(kickEnvelope * 0.92, subEnvelope * 0.80)
            let rhythmPart = rhythmEnvelope * 0.78 + frame.rhythmEnergy * 0.16
            let vocalPart  = vocalEnvelope * 0.82 + syllableEnvelope * 0.30

            rawStrength = min(1.0, max(bassPart, max(rhythmPart, vocalPart)) * 0.76 + (bassPart + vocalPart) * 0.18)
            transientEnergy = max(kickEnvelope, max(rhythmEnvelope * 0.85, syllableEnvelope * 0.85))

            let deepAnchorHz = kickEnvelope > 0.14 ? min(132.0, kickHz * 0.90) : bodyHz
            let snareHz = 174.0 + Double(min(1.0, frame.rhythmEnergy)) * 30.0

            if vocalEnvelope > 0.12 {
                // Singing active over the beat: layer low foundation + warm F1 + soft F2 cleanly (normalized to 1.0)
                let lowAmp = Double(0.34 + bassPart * 0.26)
                let f1Amp  = Double(0.34 + vocalEnvelope * 0.20)
                let f2Amp  = Double(0.18 + min(0.20, frame.f2Amp * 0.22 * (0.65 + 0.35 * frame.vocalTonality)))
                tones = [
                    (hz: deepAnchorHz, amp: lowAmp),
                    (hz: warmF1, amp: f1Amp),
                    (hz: min(1220.0, softF2), amp: f2Amp)
                ]
                displayHz = (kickEnvelope > 0.35) ? deepAnchorHz : warmF1
                pulseDurationMs = (kickEnvelope > 0.30 || syllableEnvelope > 0.28) ? 16.0 : 19.0
            } else if rhythmEnvelope > 0.16 {
                // Instrumental beat pocket when singer pauses
                tones = [
                    (hz: deepAnchorHz, amp: Double(0.50 + bassPart * 0.20)),
                    (hz: snareHz, amp: Double(0.42 + rhythmEnvelope * 0.24))
                ]
                displayHz = (rhythmEnvelope > kickEnvelope) ? snareHz : deepAnchorHz
                pulseDurationMs = 15.5
            } else {
                tones = [
                    (hz: deepAnchorHz, amp: 0.74),
                    (hz: min(155.0, bodyHz * 1.5), amp: 0.26)
                ]
                displayHz = deepAnchorHz
                pulseDurationMs = 19.0
            }

        case .subtle:
            let gentlePulse = max(kickEnvelope * 0.74, subEnvelope * 0.56) + rhythmEnvelope * 0.24
            rawStrength = powf(min(1.0, gentlePulse), 1.15)
            transientEnergy = max(kickEnvelope, rhythmEnvelope * 0.7)
            let calmHz = 74.0 + normalizedBassPitch * 28.0 + Double(kickEnvelope) * 26.0 + lowResonanceLift * 0.6
            tones = [(hz: min(140.0, calmHz), amp: 1.0)]
            displayHz = min(140.0, calmHz)
        }

        let finalLevel = applyPerceptualCurve(
            rawStrength: rawStrength,
            transientEnergy: transientEnergy,
            presetCap: preset.maxStrengthCap,
            userIntensity: userIntensity,
            envelopeGain: duckGain * velvetGain
        )

        if finalLevel < 0.03 || ptr == nil || tones.isEmpty {
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = displayHz
        os_unfair_lock_unlock(&lock)

        actuateUnsafe(
            ptr: ptr!,
            tones: tones,
            durationMs: pulseDurationMs,
            level: finalLevel,
            allowVocalFormants: allowFormants
        )
    }

    // MARK: - 4-Finger Tap Toggle & Shared MultitouchSupport Lifecycle

    func setFourFingerTapEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        let changed = (fourFingerTapEnabled != enabled)
        fourFingerTapEnabled = enabled
        resetTapGestureLocked()
        os_unfair_lock_unlock(&lock)

        guard changed else { return }
        reconcileMultitouchSubscription()
    }

    private func resetTapGestureLocked() {
        tapGestureActive = false
        tapInvalidated = false
        tapStartTime = 0
        tapMaxFingers = 0
        for i in 0..<tapAnchors.count { tapAnchors[i] = TapAnchorSlot() }
    }

    /// Registers MultitouchSupport contact frames ONLY when either Draw mode or 4-Finger Tap needs them.
    /// Completely unregisters when both are off for 0% idle overhead.
    private func reconcileMultitouchSubscription() {
        os_unfair_lock_lock(&lock)
        let shouldListen = drawModeActive || fourFingerTapEnabled
        let currentlyRegistered = mtCallbacksRegistered
        os_unfair_lock_unlock(&lock)

        if shouldListen && !currentlyRegistered {
            if !isAvailable { _ = openMotor() }
            TouchCallbackRegistry.shared.register(self)
            registerMultitouchCallbacks()
        } else if !shouldListen && currentlyRegistered {
            unregisterMultitouchCallbacks()
            TouchCallbackRegistry.shared.unregister(self)
        }
    }

    // MARK: - Multi-Finger Draw Mode

    func setDrawIntensity(_ intensity: Float) {
        os_unfair_lock_lock(&lock)
        drawIntensity = max(0.0, min(1.0, intensity))
        os_unfair_lock_unlock(&lock)
    }

    func startDrawMode(intensity: Float) {
        os_unfair_lock_lock(&lock)
        if drawModeActive {
            drawIntensity = max(0.0, min(1.0, intensity))
            os_unfair_lock_unlock(&lock)
            return
        }
        drawModeActive = true
        drawIntensity = max(0.0, min(1.0, intensity))
        drawStrokeDistance = 0
        drawSmoothSpeed = 0
        drawLastActivityTime = 0
        lastMTFrameTime = 0
        lastPointerDrawLoc = nil
        pointerDrawSpeed = 0
        _isDucked = false
        resetTapGestureLocked()
        for i in 0..<fingerSlots.count { fingerSlots[i] = FingerSlot() }
        for i in 0..<drawVisualBars.count { drawVisualBars[i] = 0 }
        os_unfair_lock_unlock(&lock)

        if !isAvailable {
            _ = openMotor()
        }

        reconcileMultitouchSubscription()
        installDrawPointerFallbackMonitors()
    }

    func stopDrawMode() {
        os_unfair_lock_lock(&lock)
        let wasActive = drawModeActive
        drawModeActive = false
        pointerPressed = false
        duckGain = 1.0
        duckUntilTime = 0
        _isDucked = false
        _lastFrequencyHz = 0
        _lastOutputLevel = 0
        resetTapGestureLocked()
        for i in 0..<fingerSlots.count { fingerSlots[i] = FingerSlot() }
        for i in 0..<drawVisualBars.count { drawVisualBars[i] = 0 }
        os_unfair_lock_unlock(&lock)

        guard wasActive else { return }

        stopDrawTimer()
        removeDrawPointerFallbackMonitors()
        reconcileMultitouchSubscription()
    }

    private func registerMultitouchCallbacks() {
        guard let mtRegisterCallback, let mtDeviceStart, let mtGetID else { return }

        os_unfair_lock_lock(&lock)
        let list = deviceList
        let targetID = motorDeviceID
        let alreadyRegistered = mtCallbacksRegistered
        os_unfair_lock_unlock(&lock)

        guard !alreadyRegistered, let list else { return }

        var matched: [UnsafeMutableRawPointer] = []
        for idx in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, idx) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var devID: UInt64 = 0
            if mtGetID(dev, &devID) == 0 && (devID == targetID || targetID == 0) {
                matched.append(dev)
            }
        }

        guard !matched.isEmpty else { return }

        for dev in matched {
            mtRegisterCallback(dev, HapticEngine.mtFrameCallback)
            mtDeviceStart(dev, 0)
        }

        os_unfair_lock_lock(&lock)
        mtRegisteredDevices = matched
        mtCallbacksRegistered = true
        os_unfair_lock_unlock(&lock)
    }

    private func unregisterMultitouchCallbacks() {
        os_unfair_lock_lock(&lock)
        let devices = mtRegisteredDevices
        let wasRegistered = mtCallbacksRegistered
        mtRegisteredDevices = []
        mtCallbacksRegistered = false
        os_unfair_lock_unlock(&lock)

        guard wasRegistered else { return }
        for dev in devices {
            mtUnregisterCallback?(dev, HapticEngine.mtFrameCallback)
            mtDeviceStop?(dev)
        }
    }

    private func installDrawPointerFallbackMonitors() {
        removeDrawPointerFallbackMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .mouseMoved, .leftMouseUp]

        drawPointerMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleDrawFallbackPointer(event)
        }
        drawPointerMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleDrawFallbackPointer(event)
            return event
        }
    }

    private func removeDrawPointerFallbackMonitors() {
        if let m = drawPointerMonitorGlobal { NSEvent.removeMonitor(m) }
        if let m = drawPointerMonitorLocal { NSEvent.removeMonitor(m) }
        drawPointerMonitorGlobal = nil
        drawPointerMonitorLocal = nil
    }

    private func handleDrawFallbackPointer(_ event: NSEvent) {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        guard drawModeActive else {
            os_unfair_lock_unlock(&lock)
            return
        }
        if (now - lastMTFrameTime) < 0.35 {
            os_unfair_lock_unlock(&lock)
            return
        }

        if event.type == .leftMouseUp {
            pointerDrawSpeed = 0
            lastPointerDrawLoc = nil
            os_unfair_lock_unlock(&lock)
            return
        }

        let loc = NSEvent.mouseLocation
        let screenW = max(1.0, NSScreen.main?.frame.width ?? 1440.0)
        pointerDrawNormX = Float(max(0.0, min(1.0, loc.x / screenW)))

        if let prev = lastPointerDrawLoc {
            let dt = max(0.004, min(0.12, now - lastPointerDrawTime))
            let dist = hypot(Double(loc.x - prev.x), Double(loc.y - prev.y))
            let speed = Float(dist / (screenW * 0.35) / dt)
            pointerDrawSpeed = min(4.0, speed)
            if speed > 0.025 {
                drawLastActivityTime = now
            }
        }
        lastPointerDrawLoc = loc
        lastPointerDrawTime = now
        let needWake = !drawTimerRunning && pointerDrawSpeed > 0.025
        os_unfair_lock_unlock(&lock)

        if needWake {
            wakeDrawTimer()
        }
    }

    /// Runs on MultitouchSupport's high-frequency callback thread. Strictly zero heap allocations.
    private func ingestMultitouchFrame(data: UnsafeMutableRawPointer?, count: Int) {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        let inDraw = drawModeActive
        let checkTap = !inDraw && fourFingerTapEnabled
        guard inDraw || checkTap else {
            os_unfair_lock_unlock(&lock)
            return
        }

        // Branch A: Lightweight 4-Finger Tap Gesture Detector (when Draw mode is OFF)
        if checkTap {
            var activeContacts = 0
            if let data, count > 0 {
                let limit = min(count, 16)
                for i in 0..<limit {
                    let rec = data.advanced(by: i * 96)
                    let state = rec.load(fromByteOffset: 20, as: Int32.self)
                    guard (3...5).contains(state) else { continue }

                    activeContacts += 1
                    let ident = rec.load(fromByteOffset: 16, as: Int32.self)
                    let nx    = rec.load(fromByteOffset: 32, as: Float.self)
                    let ny    = rec.load(fromByteOffset: 36, as: Float.self)

                    if !tapGestureActive {
                        tapGestureActive = true
                        tapInvalidated = pointerPressed
                        tapStartTime = now
                        tapMaxFingers = 0
                        for a in 0..<tapAnchors.count { tapAnchors[a] = TapAnchorSlot() }
                    }

                    // Match or store anchor position for drag rejection
                    var matchedIdx = -1
                    var freeIdx = -1
                    for a in 0..<tapAnchors.count {
                        if tapAnchors[a].used && tapAnchors[a].identifier == ident {
                            matchedIdx = a
                            break
                        } else if !tapAnchors[a].used && freeIdx == -1 {
                            freeIdx = a
                        }
                    }

                    if matchedIdx >= 0 {
                        let dx = nx - tapAnchors[matchedIdx].startX
                        let dy = ny - tapAnchors[matchedIdx].startY
                        // Reject any 4-finger swipe/drag (> 6.5% trackpad displacement)
                        if (dx * dx + dy * dy) > (0.065 * 0.065) {
                            tapInvalidated = true
                        }
                    } else if freeIdx >= 0 {
                        tapAnchors[freeIdx] = TapAnchorSlot(used: true, identifier: ident, startX: nx, startY: ny)
                    }
                }
            }

            var shouldFireFourFingerTap = false
            if activeContacts > 0 {
                if activeContacts > tapMaxFingers { tapMaxFingers = activeContacts }
                if activeContacts > 4 || (now - tapStartTime) > 0.34 {
                    tapInvalidated = true
                }
            } else if tapGestureActive {
                let elapsed = now - tapStartTime
                if !tapInvalidated && tapMaxFingers == 4 && elapsed >= 0.015 && elapsed <= 0.34 && (now - tapLastFireTime) > 0.45 {
                    tapLastFireTime = now
                    shouldFireFourFingerTap = true
                }
                resetTapGestureLocked()
            }

            os_unfair_lock_unlock(&lock)

            if shouldFireFourFingerTap {
                DispatchQueue.main.async { [weak self] in
                    self?.onFourFingerTap?()
                }
            }
            return
        }

        // Branch B: Multi-Finger Draw Mode Contact Ingestion
        lastMTFrameTime = now

        for i in 0..<fingerSlots.count {
            if fingerSlots[i].active && (now - fingerSlots[i].lastSeen) > 0.08 {
                fingerSlots[i].active = false
                fingerSlots[i].speed = 0
            }
        }

        var anyActive = false
        var anyMoving = false

        if let data, count > 0 {
            let limit = min(count, 16)
            for i in 0..<limit {
                let rec = data.advanced(by: i * 96)
                let state = rec.load(fromByteOffset: 20, as: Int32.self)
                guard (3...5).contains(state) else { continue }

                let ident = rec.load(fromByteOffset: 16, as: Int32.self)
                let nx    = rec.load(fromByteOffset: 32, as: Float.self)
                let ny    = rec.load(fromByteOffset: 36, as: Float.self)
                let vx    = rec.load(fromByteOffset: 40, as: Float.self)
                let vy    = rec.load(fromByteOffset: 44, as: Float.self)
                let size  = rec.load(fromByteOffset: 48, as: Float.self)

                var slotIdx = -1
                var freeIdx = -1
                for s in 0..<fingerSlots.count {
                    if fingerSlots[s].active && fingerSlots[s].identifier == ident {
                        slotIdx = s
                        break
                    } else if !fingerSlots[s].active && freeIdx == -1 {
                        freeIdx = s
                    }
                }
                if slotIdx == -1 { slotIdx = freeIdx }
                guard slotIdx >= 0 else { continue }

                var slot = fingerSlots[slotIdx]
                var computedSpeed: Float = 0

                if slot.active {
                    let dt = max(0.002, min(0.10, now - slot.lastSeen))
                    let deltaSpeed = hypotf(nx - slot.x, ny - slot.y) / Float(dt)
                    let hwVel = hypotf(vx, vy)
                    computedSpeed = min(5.0, max(deltaSpeed, hwVel * 0.65))
                } else {
                    computedSpeed = min(2.0, hypotf(vx, vy) * 0.65)
                }

                slot.active = true
                slot.identifier = ident
                slot.x = max(0, min(1, nx))
                slot.y = max(0, min(1, ny))
                slot.size = max(0, size)
                slot.speed = slot.speed * 0.35 + computedSpeed * 0.65
                slot.lastSeen = now
                fingerSlots[slotIdx] = slot

                anyActive = true
                if slot.speed > 0.018 { anyMoving = true }
            }
        }

        for i in 0..<fingerSlots.count {
            if fingerSlots[i].active && fingerSlots[i].lastSeen < now {
                fingerSlots[i].active = false
                fingerSlots[i].speed = 0
            }
        }

        if anyMoving || anyActive {
            drawLastActivityTime = now
        }
        let needWake = !drawTimerRunning && (anyMoving || anyActive)
        os_unfair_lock_unlock(&lock)

        if needWake {
            wakeDrawTimer()
        }
    }

    private func wakeDrawTimer() {
        drawQueue.async { [weak self] in
            guard let self else { return }
            os_unfair_lock_lock(&self.lock)
            let active = self.drawModeActive
            let alreadyRunning = self.drawTimerRunning
            if active && !alreadyRunning {
                self.drawTimerRunning = true
            }
            os_unfair_lock_unlock(&self.lock)

            guard active, !alreadyRunning else { return }

            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: self.drawQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in
                self?.processDrawTick()
            }
            self.drawTimer = timer
            timer.resume()
        }
    }

    private func stopDrawTimer() {
        drawQueue.sync { [weak self] in
            guard let self else { return }
            self.drawTimer?.cancel()
            self.drawTimer = nil
            os_unfair_lock_lock(&self.lock)
            self.drawTimerRunning = false
            os_unfair_lock_unlock(&self.lock)
        }
    }

    private func processDrawTick() {
        let now = CACurrentMediaTime()
        let dt: Float = 0.016

        os_unfair_lock_lock(&lock)
        guard drawModeActive else {
            os_unfair_lock_unlock(&lock)
            return
        }

        let ptr = motorPointer
        let intensity = drawIntensity
        let usingMT = (now - lastMTFrameTime) < 0.35

        var activeCount = 0
        var totalSpeed: Float = 0
        var maxSpeed: Float = 0
        var totalSize: Float = 0

        for b in 0..<drawVisualBars.count {
            drawVisualBars[b] *= 0.66
        }

        if usingMT {
            for i in 0..<fingerSlots.count {
                let s = fingerSlots[i]
                guard s.active && (now - s.lastSeen) < 0.09 else { continue }
                activeCount += 1
                totalSpeed += s.speed
                if s.speed > maxSpeed { maxSpeed = s.speed }
                totalSize += s.size

                let centerBar = Int((s.x * Float(drawVisualBars.count - 1)).rounded())
                let energy = min(1.0, max(0.18, s.speed * 0.72))
                for offset in -2...2 {
                    let b = centerBar + offset
                    guard b >= 0 && b < drawVisualBars.count else { continue }
                    let falloff: Float = offset == 0 ? 1.0 : (abs(offset) == 1 ? 0.58 : 0.24)
                    drawVisualBars[b] = max(drawVisualBars[b], energy * falloff)
                }
            }
        } else {
            if (now - lastPointerDrawTime) < 0.08 && pointerDrawSpeed > 0.02 {
                activeCount = 1
                totalSpeed = pointerDrawSpeed
                maxSpeed = pointerDrawSpeed
                totalSize = 1.0
                let centerBar = Int((pointerDrawNormX * Float(drawVisualBars.count - 1)).rounded())
                let energy = min(1.0, pointerDrawSpeed * 0.65)
                for offset in -2...2 {
                    let b = centerBar + offset
                    guard b >= 0 && b < drawVisualBars.count else { continue }
                    let falloff: Float = offset == 0 ? 1.0 : (abs(offset) == 1 ? 0.55 : 0.22)
                    drawVisualBars[b] = max(drawVisualBars[b], energy * falloff)
                }
            } else {
                pointerDrawSpeed *= 0.45
            }
        }

        if activeCount == 0 && (now - drawLastActivityTime) > 0.45 {
            drawSmoothSpeed = 0
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            for b in 0..<drawVisualBars.count { drawVisualBars[b] = 0 }
            drawTimerRunning = false
            let emptyBars = drawVisualBars
            os_unfair_lock_unlock(&lock)

            drawTimer?.cancel()
            drawTimer = nil
            onDrawTelemetry?(DrawTelemetry(activeFingers: 0, outputLevel: 0, frequencyHz: 0, spectrum: emptyBars))
            return
        }

        if activeCount == 0 || maxSpeed < 0.018 || intensity <= 0.005 {
            drawSmoothSpeed *= 0.35
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            let barsCopy = drawVisualBars
            os_unfair_lock_unlock(&lock)

            onDrawTelemetry?(DrawTelemetry(activeFingers: activeCount, outputLevel: 0, frequencyHz: 0, spectrum: barsCopy))
            return
        }

        let blendedSpeed = (maxSpeed * 0.68 + (totalSpeed / Float(activeCount)) * 0.32)
        drawSmoothSpeed += (blendedSpeed - drawSmoothSpeed) * 0.42
        drawStrokeDistance += Double(drawSmoothSpeed * dt)

        let avgSize = totalSize / Float(max(1, activeCount))
        let pressureWarmth = min(1.0, max(0.0, (avgSize - 0.6) / 2.2))
        let speedNorm = min(1.0, powf(drawSmoothSpeed / 1.85, 0.72))

        let slowFactor = max(0.0, 1.0 - Double(drawSmoothSpeed / 0.55))
        let spatialGrain = 0.52 + 0.48 * sin(drawStrokeDistance * 165.0)
        let grainEnvelope = Float(1.0 - slowFactor * (1.0 - spatialGrain) * 0.65)

        let slowGrainHz = 148.0 + Double(min(1.0, drawSmoothSpeed * 2.2)) * 46.0
        let fastGlideHz = 76.0 + Double(speedNorm) * 74.0
        let primaryHz = (slowGrainHz * slowFactor + fastGlideHz * (1.0 - slowFactor)) - Double(pressureWarmth) * 18.0
        let clampedPrimaryHz = min(maxTactileHz, max(minTactileHz, primaryHz))

        var tones: [(hz: Double, amp: Double)]
        if activeCount >= 3 {
            tones = [
                (hz: max(62.0, clampedPrimaryHz * 0.68), amp: 0.44),
                (hz: clampedPrimaryHz, amp: 0.36),
                (hz: min(210.0, clampedPrimaryHz * 1.38), amp: 0.20)
            ]
        } else if activeCount == 2 {
            tones = [
                (hz: max(64.0, clampedPrimaryHz * 0.78), amp: 0.54),
                (hz: min(208.0, clampedPrimaryHz * 1.24), amp: 0.46)
            ]
        } else {
            tones = [
                (hz: clampedPrimaryHz, amp: 0.82),
                (hz: min(210.0, clampedPrimaryHz * 1.22), amp: 0.18)
            ]
        }

        let fingerFullness: Float = min(1.22, 1.0 + Float(activeCount - 1) * 0.11)
        let rawStroke = min(1.0, (0.24 + speedNorm * 0.66 + pressureWarmth * 0.14) * grainEnvelope * fingerFullness)

        let finalLevel = applyPerceptualCurve(
            rawStrength: rawStroke,
            transientEnergy: Float(slowFactor) * 0.55 + speedNorm * 0.35,
            presetCap: 0.84,
            userIntensity: intensity,
            envelopeGain: 1.0
        )

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = clampedPrimaryHz
        let barsCopy = drawVisualBars
        os_unfair_lock_unlock(&lock)

        if let ptr, finalLevel >= 0.03 {
            let durationMs = slowFactor > 0.45 ? 13.5 : 18.0
            actuateUnsafe(ptr: ptr, tones: tones, durationMs: durationMs, level: finalLevel, allowVocalFormants: false)
        }

        onDrawTelemetry?(DrawTelemetry(
            activeFingers: activeCount,
            outputLevel: min(1.0, finalLevel / 0.84),
            frequencyHz: clampedPrimaryHz,
            spectrum: barsCopy
        ))
    }

    // MARK: - Subtle UI Micro-Interaction Haptics

    private func actuateIfOpen(
        tones: [(hz: Double, amp: Double)],
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool = false
    ) {
        os_unfair_lock_lock(&lock)
        let ptr = motorPointer
        os_unfair_lock_unlock(&lock)
        guard let ptr else { return }
        actuateUnsafe(ptr: ptr, tones: tones, durationMs: durationMs, level: level, allowVocalFormants: allowVocalFormants)
    }

    /// Signature tactile preview when switching presets or toggling VibePAD.
    func playMicroConfirmation(preset: FeelPreset, intensity: Float, turningOff: Bool = false) {
        guard isAvailable else { return }

        let u = max(0.0, min(1.0, intensity))
        let scale: Float = u <= 0.005 ? 0.30 : (0.34 + 0.48 * powf(u, 0.65))

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if turningOff {
                self.actuateIfOpen(tones: [(hz: 70, amp: 1.0)], durationMs: 14, level: 0.28 * scale)
                return
            }

            switch preset {
            case .bassOnly:
                self.actuateIfOpen(tones: [(hz: 72, amp: 0.76), (hz: 110, amp: 0.24)], durationMs: 24, level: 0.68 * scale)

            case .rhythm:
                self.actuateIfOpen(tones: [(hz: 82, amp: 1.0)], durationMs: 18, level: 0.58 * scale)
                usleep(60_000)
                self.actuateIfOpen(tones: [(hz: 180, amp: 1.0)], durationMs: 13, level: 0.46 * scale)

            case .rhythmBass:
                self.actuateIfOpen(tones: [(hz: 68, amp: 0.70), (hz: 120, amp: 0.30)], durationMs: 22, level: 0.68 * scale)
                usleep(58_000)
                self.actuateIfOpen(tones: [(hz: 76, amp: 0.45), (hz: 186, amp: 0.55)], durationMs: 15, level: 0.54 * scale)

            case .lyrics:
                // Warm vocal-like "oo-ah" rising formant hum
                self.actuateIfOpen(
                    tones: [(hz: 135, amp: 0.30), (hz: 240, amp: 0.45), (hz: 640, amp: 0.25)],
                    durationMs: 24,
                    level: 0.48 * scale,
                    allowVocalFormants: true
                )
                usleep(52_000)
                self.actuateIfOpen(
                    tones: [(hz: 155, amp: 0.28), (hz: 310, amp: 0.44), (hz: 860, amp: 0.28)],
                    durationMs: 24,
                    level: 0.52 * scale,
                    allowVocalFormants: true
                )

            case .fullSong:
                // Deep bass kick paired with warm vocal chord shimmer
                self.actuateIfOpen(
                    tones: [(hz: 72, amp: 0.52), (hz: 260, amp: 0.30), (hz: 740, amp: 0.18)],
                    durationMs: 24,
                    level: 0.62 * scale,
                    allowVocalFormants: true
                )

            case .subtle:
                self.actuateIfOpen(tones: [(hz: 96, amp: 1.0)], durationMs: 16, level: 0.34 * scale)
            }
        }
    }

    /// Subtle single tactile tick when toggling via 4-Finger Tap.
    func playFourFingerConfirmation(turningOn: Bool, intensity: Float) {
        guard isAvailable else { return }
        let scale = max(0.32, min(0.70, 0.32 + 0.42 * powf(max(0, min(1, intensity)), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let hz: Double = turningOn ? 128.0 : 82.0
            self?.actuateIfOpen(tones: [(hz: hz, amp: 1.0)], durationMs: 15, level: 0.42 * scale)
        }
    }

    /// Subtle pencil-sketch tactile flourish when toggling Draw Mode.
    func playDrawConfirmation(enabled: Bool, intensity: Float) {
        guard isAvailable else { return }

        let scale = max(0.30, min(0.75, 0.32 + 0.46 * powf(max(0, min(1, intensity)), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if enabled {
                self.actuateIfOpen(tones: [(hz: 138, amp: 1.0)], durationMs: 12, level: 0.38 * scale)
                usleep(38_000)
                self.actuateIfOpen(tones: [(hz: 178, amp: 1.0)], durationMs: 12, level: 0.44 * scale)
            } else {
                self.actuateIfOpen(tones: [(hz: 86, amp: 1.0)], durationMs: 14, level: 0.30 * scale)
            }
        }
    }

    // MARK: - Low-Level Safe Actuation (adapted from nospeaker.swift)

    /// Drives the trackpad actuator with strict hardware safety invariants:
    /// - Pure tactile modes strictly clamped to 60–215 Hz; warm vocal formant modes capped at <= 1,400 Hz
    /// - Tone amplitudes always normalized to sum to 1.0 (prevents driver stalling)
    /// - Duration clamped to 8–40 ms
    /// - Overall level strictly capped at <= hardMaxLevel (0.90)
    private func actuateUnsafe(
        ptr: UnsafeMutableRawPointer,
        tones: [(hz: Double, amp: Double)],
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        guard let mtActuationCreate, let mtActuationPlay, !tones.isEmpty else { return }

        let safeMs = max(minPulseMs, min(maxPulseMs, durationMs))
        let safeLevel = min(hardMaxLevel, max(0.0, level))
        let maxHz = allowVocalFormants ? maxFormantHz : maxTactileHz
        let ampSum = max(tones.reduce(0.0) { $0 + max(0.0, $1.amp) }, 0.0001)

        let toneDicts: [[String: Any]] = tones.map { tone in
            let safeHz = min(maxHz, max(minTactileHz, tone.hz))
            return [
                "Type": "Sine",
                "Amplitude": max(0.0, tone.amp) / ampSum,
                "DurationMS": safeMs,
                "DelayMS": 0.0,
                "FrequencykHz": safeHz / 1000.0
            ]
        }

        let shape: [String: Any] = [
            "BaseWaveform": [
                "Type": "Gaussian",
                "Amplitude": 0.0,
                "DurationMS": safeMs
            ],
            "Tones": toneDicts
        ]

        guard let actuation = mtActuationCreate(shape as CFDictionary, 0) else { return }
        _ = mtActuationPlay(actuation, ptr, 0, safeLevel, 0)
        Unmanaged<AnyObject>.fromOpaque(actuation).release()
    }
}
