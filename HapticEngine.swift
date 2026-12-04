// HapticEngine.swift
// VibePAD V2 — Native Force Touch Trackpad Haptic Engine, Pitch-Synchronous 3-Formant
// Vocal Articulation Engine (pushed to the max off os6/nospeaker), 2-Texture Multi-Finger
// Draw Synth (V1 Regular + Micro-Clicks), Intrinsic Ringtone Sync, and 4-Finger Tap Detector.
//
// MultitouchSupport.framework dynamic bridge adapted from os6/nospeaker (MIT License).
// Enforces strict hardware safety invariants (hardMaxLevel <= 0.90, normalized amplitudes = 1.0,
// click/drag ducking, and clean MTActuatorClose teardown).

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
        case .lyrics:     return "Max vocal formant articulation"
        case .fullSong:   return "Articulated vocals + bass + beat"
        case .subtle:     return "Soft background pulse"
        }
    }

    /// Maximum safe actuator output ceiling for this preset (strictly <= 0.90).
    var maxStrengthCap: Float {
        switch self {
        case .bassOnly:   return 0.88
        case .rhythm:     return 0.82
        case .rhythmBass: return 0.88
        case .lyrics:     return 0.88
        case .fullSong:   return 0.88
        case .subtle:     return 0.52
        }
    }

    /// Whether AudioAnalyzer runs stereo Mid/Side 12 kHz LPC vocal formant & pitch extraction.
    var needsVocalDSP: Bool {
        self == .lyrics || self == .fullSong
    }

    /// Whether HapticEngine runs the pitch-synchronous glottal vocal synthesizer loop.
    var usesPitchSyncVocalEngine: Bool {
        self == .lyrics || self == .fullSong
    }
}

// MARK: - 2 Multi-Finger Draw Textures (Exact V1 Regular + Micro-Clicks)

enum DrawTexture: String, CaseIterable, Identifiable {
    case regular     = "regular"
    case microClicks = "microClicks"

    var id: String { rawValue }

    /// Migrates any retired texture names cleanly back to `.regular`.
    static func fromStored(_ raw: String?) -> DrawTexture {
        guard let raw else { return .regular }
        return DrawTexture(rawValue: raw) ?? .regular
    }

    var title: String {
        switch self {
        case .regular:     return "Regular"
        case .microClicks: return "Micro-Clicks"
        }
    }

    var shortDescription: String {
        switch self {
        case .regular:     return "Adaptive pencil grain & glide"
        case .microClicks: return "Crisp mechanical distance ticks"
        }
    }
}

// MARK: - Tactile Frame (Audio DSP -> Haptic Engine)

struct TactileFrame {
    var subBass: Float = 0             // 28–86 Hz sustained energy (0...1)
    var kickEnergy: Float = 0          // 86–175 Hz punch energy (0...1)
    var rhythmEnergy: Float = 0        // 175–420 Hz snare/clap body (0...1)
    var kickOnset: Float = 0           // Kick transient impulse (0...1)
    var rhythmOnset: Float = 0         // Percussive rhythm impulse (0...1)
    var bassCentroidHz: Double = 78    // Musical low-end centroid

    // Full 3-Formant LPC Vocal Articulation fields (populated in Lyrics & Full Song)
    var vocalEnergy: Float = 0         // Isolated center-vocal energy (0...1)
    var syllableOnset: Float = 0       // Syllabic / word-start impulse (0...1)
    var vocalTonality: Float = 0       // Harmonicity / vocal confidence (0...1)
    var vocalPitchHz: Double = 165     // Exact autocorrelation pitch f0 (85–420 Hz)
    var isVoiced: Bool = false         // True on sung vowels/voiced phonemes; false on unvoiced consonants
    var consonantEnergy: Float = 0     // Unvoiced consonant energy (s/t/sh/k/ch/f) (0...1)
    var consonantHz: Double = 3200     // Unvoiced spectral centroid (2,200–4,100 Hz)
    var f1Hz: Double = 500             // LPC 1st vocal formant (220–1,000 Hz)
    var f2Hz: Double = 1550            // LPC 2nd vocal formant (700–2,850 Hz)
    var f3Hz: Double = 2650            // LPC 3rd vocal formant (1,750–3,950 Hz)
    var f1Amp: Float = 0.55            // LPC F1 resonance gain
    var f2Amp: Float = 0.35            // LPC F2 resonance gain
    var f3Amp: Float = 0.10            // LPC F3 resonance gain

    // Ringtone Sync fields (populated when an incoming call is ringing)
    var ringtoneEnergy: Float = 0      // Targeted ringtone envelope (0...1)
    var ringtoneCentroidNorm: Float = 0.5 // Ringtone pitch contour (0...1)
    var ringtoneOnset: Float = 0       // Chime/trill transient (0...1)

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

// MARK: - Zero-Allocation Fixed-Capacity Touch & Vocal Structs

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

/// Snapshot consumed by the high-precision pitch-synchronous vocal articulation thread.
private struct VocalVoiceSnapshot {
    var active: Bool = false
    var isFullSong: Bool = false
    var voiced: Bool = false
    var f0: Double = 165.0
    var f1: Double = 500.0
    var f2: Double = 1550.0
    var f3: Double = 2650.0
    var amp1: Double = 0.55
    var amp2: Double = 0.35
    var amp3: Double = 0.10
    var consonantHz: Double = 3200.0
    var consonantLevel: Float = 0.0
    var vocalLevel: Float = 0.0
    // Low-end anchor blended in Full Song mode
    var lowAnchorHz: Double = 78.0
    var lowAnchorStrength: Float = 0.0
    var updatedAt: CFTimeInterval = 0.0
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
    private let maxTactileHz: Double = 215.0    // Strict silent tactile cap for Bass / Rhythm / Subtle / Draw / Ringtone
    private let maxVocalHz: Double = 4200.0     // Full nospeaker vocal formant ceiling strictly for Lyrics & Full Song
    private let minPulseMs: Double = 2.6        // Allows pitch-sync glottal pulses up to ~380 Hz (matching nospeaker)
    private let maxPulseMs: Double = 40.0

    // High-resolution Mach clock conversion for pitch-synchronous vocal pulse scheduling
    private let ticksPerSecond: Double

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
    private var ringtoneEnvelope: Float = 0
    private var kickPitchPhase: Double = 0
    private var smoothF0: Double = 165.0
    private var smoothF1: Double = 500.0
    private var smoothF2: Double = 1550.0
    private var smoothF3: Double = 2650.0

    // Dedicated demand-driven pitch-synchronous vocal thread (0% CPU when not in Lyrics/Full Song)
    private var vocalSnapshot = VocalVoiceSnapshot()
    private var vocalThreadStopRequested: Bool = false
    private var vocalThreadRunning: Bool = false
    private var vocalThread: Thread?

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

    // Draw Mode state (2 textures: V1 Regular + Micro-Clicks)
    private static let zeroDrawSpectrum: [Float] = Array(repeating: 0, count: 21)
    private var drawModeActive: Bool = false
    private var drawSpectrumEnabled: Bool = false
    private var drawIntensity: Float = 0.72
    private var drawTexture: DrawTexture = .regular
    private var fingerSlots: [FingerSlot] = Array(repeating: FingerSlot(), count: 10)
    private var lastMTFrameTime: CFTimeInterval = 0
    private var lastPointerDrawLoc: NSPoint?
    private var lastPointerDrawTime: CFTimeInterval = 0
    private var pointerDrawSpeed: Float = 0
    private var pointerDrawNormX: Float = 0.5
    private var drawStrokeDistance: Double = 0
    private var drawClickDistanceAccum: Double = 0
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
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        self.ticksPerSecond = 1e9 * Double(tb.denom) / Double(max(1, tb.numer))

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
        stopPitchSyncVocalLoop()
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
        stopPitchSyncVocalLoop()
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
        stopPitchSyncVocalLoop()
        os_unfair_lock_lock(&lock)
        kickEnvelope = 0
        rhythmEnvelope = 0
        subEnvelope = 0
        vocalEnvelope = 0
        syllableEnvelope = 0
        ringtoneEnvelope = 0
        kickPitchPhase = 0
        vocalSnapshot = VocalVoiceSnapshot()
        wasFrameSilent = true
        silenceStartTime = CACurrentMediaTime()
        fadeInProgress = velvetFadeInEnabled ? 0.0 : 1.0
        _lastFrequencyHz = 0
        _lastOutputLevel = 0
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Velvet Fade-In & Draw Texture Configuration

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

    func setDrawTexture(_ texture: DrawTexture) {
        os_unfair_lock_lock(&lock)
        drawTexture = texture
        drawClickDistanceAccum = 0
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

        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            tapInvalidated = true
        }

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

    private func applyPerceptualCurve(
        rawStrength: Float,
        transientEnergy: Float,
        presetCap: Float,
        userIntensity: Float,
        envelopeGain: Float
    ) -> Float {
        let u = max(0.0, min(1.0, userIntensity))
        guard u > 0.005, rawStrength > 0.030, envelopeGain > 0.005 else { return 0.0 }

        let perceptualGain: Float = 0.20 + 0.80 * powf(u, 0.66)
        let lowRangeFactor = max(0.0, 1.0 - (u / 0.55))
        let transientBoost: Float = 1.0 + lowRangeFactor * 0.44 * min(1.0, transientEnergy * 1.25)

        let shapedStrength = min(1.0, rawStrength * transientBoost)
        let scaled = shapedStrength * presetCap * perceptualGain

        let activityFactor = min(1.0, (rawStrength - 0.030) * 2.8)
        let minFloor = (0.095 + 0.055 * min(1.0, u * 3.5)) * activityFactor * (0.65 + 0.35 * transientEnergy)

        let lifted = max(scaled, minFloor)
        return min(hardMaxLevel, lifted * envelopeGain)
    }

    // MARK: - Dedicated Pitch-Synchronous Vocal Articulation Thread (nospeaker Pushed to the Max)

    /// Starts the high-precision pitch-synchronous vocal thread ONLY when Lyrics or Full Song has active vocals.
    private func ensurePitchSyncVocalLoopRunning() {
        os_unfair_lock_lock(&lock)
        if vocalThreadRunning {
            os_unfair_lock_unlock(&lock)
            return
        }
        vocalThreadStopRequested = false
        vocalThreadRunning = true
        os_unfair_lock_unlock(&lock)

        let thread = Thread { [weak self] in
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
            self?.runPitchSyncVocalLoop()
        }
        thread.name = "com.vibepad.vocalsync"
        os_unfair_lock_lock(&lock)
        vocalThread = thread
        os_unfair_lock_unlock(&lock)
        thread.start()
    }

    func stopPitchSyncVocalLoop() {
        os_unfair_lock_lock(&lock)
        vocalThreadStopRequested = true
        vocalSnapshot.active = false
        vocalThread = nil
        os_unfair_lock_unlock(&lock)
    }

    /// Precision sleep helper adapted from nospeaker.swift: sleeps cleanly, spins only final ~0.35 ms
    /// (cuts vocal-thread busy-wait CPU by ~70% while keeping glottal pitch jitter under ~0.15 ms).
    private func waitUntilMach(_ targetTicks: UInt64) {
        let spinMargin = UInt64(0.00035 * ticksPerSecond)
        while true {
            let nowTicks = mach_absolute_time()
            if nowTicks >= targetTicks { return }

            os_unfair_lock_lock(&lock)
            let stop = vocalThreadStopRequested
            os_unfair_lock_unlock(&lock)
            if stop { return }

            if targetTicks - nowTicks > spinMargin {
                let sleepUs = UInt32(min(50_000.0, Double(targetTicks - nowTicks - spinMargin) / ticksPerSecond * 1e6))
                if sleepUs > 80 { usleep(sleepUs) }
            }
        }
    }

    /// Drives the trackpad actuator at the singer's exact glottal period (`1 / f0`) using
    /// 3-formant LPC synthesis (`F1 + F2 + F3`) + unvoiced consonant bursts (`s/t/sh/k/f`).
    /// Auto-exits cleanly after ~0.35 s of silence or mode switch for 0% idle CPU.
    private func runPitchSyncVocalLoop() {
        var idleSince: CFTimeInterval = 0
        var nextFireTick = mach_absolute_time()

        while true {
            let now = CACurrentMediaTime()

            os_unfair_lock_lock(&lock)
            let stop = vocalThreadStopRequested || drawModeActive
            let snap = vocalSnapshot
            let ptr = motorPointer
            let ducked = pointerPressed || (now < duckUntilTime)
            if stop {
                vocalThreadRunning = false
                vocalThread = nil
                os_unfair_lock_unlock(&lock)
                return
            }

            let stale = (now - snap.updatedAt) > 0.12
            let silent = !snap.active || stale || ducked || (snap.vocalLevel < 0.03 && snap.consonantLevel < 0.03)
            if silent {
                if idleSince == 0 { idleSince = now }
                if (now - idleSince) > 0.35 {
                    vocalThreadRunning = false
                    vocalThread = nil
                    os_unfair_lock_unlock(&lock)
                    return
                }
                os_unfair_lock_unlock(&lock)
                usleep(8_000)
                nextFireTick = mach_absolute_time()
                continue
            }
            idleSince = 0
            os_unfair_lock_unlock(&lock)

            guard let ptr else {
                usleep(12_000)
                continue
            }

            let stepSec: Double = autoreleasepool {
                if snap.voiced && snap.vocalLevel >= 0.03 {
                    // Exact glottal pitch period (1 / f0), clamped safely to 85–385 Hz (~2.6–11.8 ms)
                    let clampedF0 = max(85.0, min(385.0, snap.f0))
                    let period = 1.0 / clampedF0
                    // 1.15x Gaussian tail overlap-add (FOF formant smoothing): removes inter-pulse buzz while locking 1:1 to f0
                    let ms = min(13.5, max(minPulseMs, period * 1150.0))

                    // Physics-based LRA frequency-tilt equalization:
                    // Force Touch actuator radiates F1 (250–800 Hz) strongly but rolls off steadily at F2/F3 (1–3.8 kHz).
                    // Compensating F2 (2.2x -> 3.7x across 750..2,600 Hz) and F3 (1.3x -> 2.1x) projects crisp vowel
                    // articulation off the glass while keeping amplitudes normalized to 1.0 and level <= 0.90.
                    let f1W = max(0.14, snap.amp1) * (0.70 + 0.30 * min(1.0, snap.f1 / 800.0))
                    let f2Tilt = 2.20 + 1.50 * min(1.0, max(0.0, (snap.f2 - 750.0) / 1850.0))
                    let f2W = max(0.32, snap.amp2 * f2Tilt)

                    if snap.isFullSong && snap.lowAnchorStrength > 0.14 {
                        // Full Song: weave deep low-end punch right alongside frequency-compensated F1 & F2 formants!
                        let lowW = Double(0.30 + snap.lowAnchorStrength * 0.32)
                        let tones: [(hz: Double, amp: Double)] = [
                            (hz: snap.lowAnchorHz, amp: lowW),
                            (hz: snap.f1, amp: f1W * 0.90),
                            (hz: snap.f2, amp: f2W * 0.92)
                        ]
                        actuateUnsafe(ptr: ptr, tones: tones, durationMs: ms, level: snap.vocalLevel, allowVocalFormants: true)
                    } else {
                        // Pure Lyrics pushed to max:
                        // Frequency-compensated F1 + F2 + crisp F3 (or voiced fricative bite for z/v/j/zh!)
                        let tones: [(hz: Double, amp: Double)]
                        if snap.consonantLevel > 0.24 {
                            let fricHz = max(2350.0, min(4150.0, snap.consonantHz))
                            tones = [
                                (hz: snap.f1, amp: f1W),
                                (hz: snap.f2, amp: f2W),
                                (hz: fricHz, amp: Double(snap.consonantLevel) * 0.85)
                            ]
                        } else if snap.amp3 > 0.03 {
                            let f3Tilt = 1.30 + 0.80 * min(1.0, max(0.0, (snap.f3 - 1900.0) / 1600.0))
                            tones = [
                                (hz: snap.f1, amp: f1W),
                                (hz: snap.f2, amp: f2W),
                                (hz: snap.f3, amp: snap.amp3 * f3Tilt)
                            ]
                        } else {
                            tones = [
                                (hz: snap.f1, amp: f1W),
                                (hz: snap.f2, amp: f2W)
                            ]
                        }
                        actuateUnsafe(ptr: ptr, tones: tones, durationMs: ms, level: snap.vocalLevel, allowVocalFormants: true)
                    }
                    return period
                } else if snap.consonantLevel >= 0.03 {
                    // Crisp unvoiced speech/lyric consonants (s, sh, t, k, p, f, ch) — razor-sharp 3.4 ms burst
                    let cHz = max(2350.0, min(4020.0, snap.consonantHz))
                    let tones: [(hz: Double, amp: Double)] = [
                        (hz: max(2150.0, cHz - Double.random(in: 140...360)), amp: 1.0),
                        (hz: cHz + Double.random(in: -90...90), amp: 1.25),
                        (hz: min(4180.0, cHz + Double.random(in: 140...360)), amp: 1.0)
                    ]
                    actuateUnsafe(ptr: ptr, tones: tones, durationMs: 3.6, level: snap.consonantLevel, allowVocalFormants: true)
                    return 0.0034
                } else {
                    return 0.008
                }
            }

            let stepTicks = UInt64(stepSec * ticksPerSecond)
            let nowTicks = mach_absolute_time()
            nextFireTick = max(nowTicks + UInt64(0.001 * ticksPerSecond), nextFireTick + stepTicks)
            // Prevent drift backlog if OS briefly preempted the thread
            if nextFireTick > nowTicks + UInt64(0.025 * ticksPerSecond) {
                nextFireTick = nowTicks + stepTicks
            }
            waitUntilMach(nextFireTick)
        }
    }

    // MARK: - Musical Tactile & Vocal Frame Processing (100 Hz / 10 ms DSP Hop)

    func processTick(frame: TactileFrame, preset: FeelPreset, userIntensity: Float, dt: Float = 0.010) {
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
            vocalSnapshot.active = false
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
            kickEnvelope *= 0.78
            rhythmEnvelope *= 0.72
            subEnvelope *= 0.80
            vocalEnvelope *= 0.78
            syllableEnvelope *= 0.72
            vocalSnapshot.active = false
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        if wasFrameSilent {
            wasFrameSilent = false
            if velvetFadeInEnabled && (now - silenceStartTime) >= 0.45 {
                fadeInProgress = 0.0
            }
        }

        let velvetGain: Float
        if velvetFadeInEnabled && fadeInProgress < 1.0 {
            fadeInProgress = min(1.0, fadeInProgress + dt / 0.35)
            velvetGain = 1.0 - powf(1.0 - fadeInProgress, 2.4)
        } else {
            velvetGain = 1.0
        }

        // 1. Update sculpted envelopes (calibrated for crisp 10 ms hop)
        if frame.kickOnset > kickEnvelope {
            kickEnvelope = min(1.0, frame.kickOnset)
            kickPitchPhase = 0.0
        } else {
            kickEnvelope *= expf(-dt / 0.042)
            kickPitchPhase += Double(dt)
        }

        if frame.rhythmOnset > rhythmEnvelope {
            rhythmEnvelope = min(1.0, frame.rhythmOnset)
        } else {
            rhythmEnvelope *= expf(-dt / 0.024)
        }

        let subTarget = powf(max(0, min(1, frame.subBass)), 1.22)
        let subCoeff = subTarget > subEnvelope ? (1.0 - expf(-dt / 0.014)) : (1.0 - expf(-dt / 0.068))
        subEnvelope += (subTarget - subEnvelope) * subCoeff

        // Exact nospeaker upward speech compression (pow 0.45) with crisp 4 ms attack / 18 ms release
        // so soft syllables project clearly while stop-consonant gaps between words stay razor-clean!
        let vocalGateTarget: Float = frame.vocalEnergy > 0.045 ? powf(min(1.0, frame.vocalEnergy), 0.45) : 0.0
        let vocalCoeff = vocalGateTarget > vocalEnvelope ? (1.0 - expf(-dt / 0.004)) : (1.0 - expf(-dt / 0.018))
        vocalEnvelope += (vocalGateTarget - vocalEnvelope) * vocalCoeff

        if frame.syllableOnset > syllableEnvelope {
            syllableEnvelope = min(1.0, frame.syllableOnset)
        } else {
            syllableEnvelope *= expf(-dt / 0.024)
        }

        // Zero extra lag: AudioAnalyzer already applies an onset-reset 3-frame median filter!
        if frame.vocalEnergy > 0.045 {
            smoothF0 = frame.vocalPitchHz
            smoothF1 = frame.f1Hz
            smoothF2 = frame.f2Hz
            smoothF3 = frame.f3Hz
        }

        // 2. Low-end tactile frequencies (60–215 Hz)
        let normalizedBassPitch = max(0.0, min(1.0, (frame.bassCentroidHz - 38.0) / 115.0))
        let bodyHz = 62.0 + normalizedBassPitch * 38.0
        let lowResonanceLift = Double(max(0.0, 1.0 - userIntensity / 0.45)) * 14.0
        let kickHz = 66.0 + 76.0 * exp(-kickPitchPhase / 0.022) + lowResonanceLift

        // 3. Branch: Pitch-Synchronous Vocal Modes (Lyrics & Full Song when singing)
        if preset == .lyrics {
            let vocalRaw = min(1.0, vocalEnvelope * 0.96 + syllableEnvelope * 0.22)
            let consonantRaw = frame.consonantEnergy > 0.11 ? min(1.0, powf(frame.consonantEnergy, 0.48) * 0.86) : 0.0

            // Dedicated high-projection speech curve (strictly capped <= hardMaxLevel = 0.90)
            let u = max(0.0, min(1.0, userIntensity))
            let speechSliderGain: Float = u <= 0.005 ? 0.0 : (0.30 + 0.70 * powf(u, 0.55))
            let vocalLevel = min(hardMaxLevel, vocalRaw * preset.maxStrengthCap * speechSliderGain * duckGain * velvetGain)
            let consonantLevel = min(hardMaxLevel * 0.86, consonantRaw * preset.maxStrengthCap * 0.88 * speechSliderGain * duckGain * velvetGain)

            let activeNow = (vocalLevel >= 0.03) || (consonantLevel >= 0.03)
            vocalSnapshot = VocalVoiceSnapshot(
                active: activeNow,
                isFullSong: false,
                voiced: frame.isVoiced,
                f0: smoothF0,
                f1: smoothF1,
                f2: smoothF2,
                f3: smoothF3,
                amp1: Double(frame.f1Amp),
                amp2: Double(frame.f2Amp),
                amp3: Double(frame.f3Amp),
                consonantHz: frame.consonantHz,
                consonantLevel: consonantLevel,
                vocalLevel: vocalLevel,
                lowAnchorHz: 0,
                lowAnchorStrength: 0,
                updatedAt: now
            )

            _lastOutputLevel = max(vocalLevel, consonantLevel)
            _lastFrequencyHz = activeNow ? (vocalSnapshot.voiced ? smoothF2 : frame.consonantHz) : 0
            os_unfair_lock_unlock(&lock)

            if activeNow {
                ensurePitchSyncVocalLoopRunning()
            }
            return
        }

        if preset == .fullSong {
            let bassPart = max(kickEnvelope * 0.94, subEnvelope * 0.82)
            let rhythmPart = rhythmEnvelope * 0.80 + frame.rhythmEnergy * 0.16
            let vocalPresent = vocalEnvelope > 0.12 && frame.isVoiced

            if vocalPresent {
                // Singing + beat together: drive pitch-synchronous thread with lowAnchor + F1 + F2!
                let combinedRaw = min(1.0, max(bassPart, vocalEnvelope) * 0.82 + min(bassPart, vocalEnvelope) * 0.24)
                let finalLevel = applyPerceptualCurve(
                    rawStrength: combinedRaw,
                    transientEnergy: max(kickEnvelope, syllableEnvelope),
                    presetCap: preset.maxStrengthCap,
                    userIntensity: userIntensity,
                    envelopeGain: duckGain * velvetGain
                )
                let deepAnchorHz = kickEnvelope > 0.14 ? min(132.0, kickHz * 0.90) : bodyHz

                vocalSnapshot = VocalVoiceSnapshot(
                    active: finalLevel >= 0.03,
                    isFullSong: true,
                    voiced: true,
                    f0: smoothF0,
                    f1: smoothF1,
                    f2: smoothF2,
                    f3: smoothF3,
                    amp1: Double(frame.f1Amp),
                    amp2: Double(frame.f2Amp),
                    amp3: Double(frame.f3Amp),
                    consonantHz: frame.consonantHz,
                    consonantLevel: 0,
                    vocalLevel: finalLevel,
                    lowAnchorHz: deepAnchorHz,
                    lowAnchorStrength: bassPart,
                    updatedAt: now
                )
                _lastOutputLevel = finalLevel
                _lastFrequencyHz = (kickEnvelope > 0.35) ? deepAnchorHz : smoothF2
                os_unfair_lock_unlock(&lock)

                if finalLevel >= 0.03 {
                    ensurePitchSyncVocalLoopRunning()
                }
                return
            } else {
                // Instrumental section in Full Song: pause vocal thread cleanly & drive pure punchy bass+rhythm!
                vocalSnapshot.active = false
                let rawStrength = min(1.0, max(bassPart, rhythmPart) * 0.84 + subEnvelope * 0.18)
                let finalLevel = applyPerceptualCurve(
                    rawStrength: rawStrength,
                    transientEnergy: max(kickEnvelope, rhythmEnvelope),
                    presetCap: preset.maxStrengthCap,
                    userIntensity: userIntensity,
                    envelopeGain: duckGain * velvetGain
                )
                let deepAnchorHz = kickEnvelope > 0.14 ? min(134.0, kickHz * 0.92) : bodyHz
                let snareHz = 174.0 + Double(min(1.0, frame.rhythmEnergy)) * 30.0
                let tones: [(hz: Double, amp: Double)]
                let displayHz: Double
                let durMs: Double
                if rhythmEnvelope > 0.16 {
                    tones = [(hz: deepAnchorHz, amp: 0.54), (hz: snareHz, amp: 0.46)]
                    displayHz = (rhythmEnvelope > kickEnvelope) ? snareHz : deepAnchorHz
                    durMs = 12.5
                } else {
                    tones = [(hz: deepAnchorHz, amp: 0.74), (hz: min(148.0, bodyHz * 1.5), amp: 0.26)]
                    displayHz = deepAnchorHz
                    durMs = 13.0
                }

                if finalLevel < 0.03 || ptr == nil {
                    _lastOutputLevel = 0
                    _lastFrequencyHz = 0
                    os_unfair_lock_unlock(&lock)
                    return
                }
                _lastOutputLevel = finalLevel
                _lastFrequencyHz = displayHz
                os_unfair_lock_unlock(&lock)
                actuateUnsafe(ptr: ptr!, tones: tones, durationMs: durMs, level: finalLevel, allowVocalFormants: false)
                return
            }
        }

        // Non-vocal presets: ensure vocal thread is parked
        vocalSnapshot.active = false

        var tones: [(hz: Double, amp: Double)] = []
        var rawStrength: Float = 0.0
        var transientEnergy: Float = 0.0
        var displayHz: Double = bodyHz
        var pulseDurationMs: Double = 13.0 // Crisp micro-overlap on 10 ms DSP hop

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
                pulseDurationMs = 11.5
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
                pulseDurationMs = 12.0
            } else if rhythmEnvelope > 0.16 {
                tones = [
                    (hz: snareHz, amp: 0.70),
                    (hz: max(66.0, bodyHz), amp: 0.30)
                ]
                displayHz = snareHz
                pulseDurationMs = 11.5
            } else if kickEnvelope > 0.12 {
                tones = [
                    (hz: deepAnchorHz, amp: 0.70),
                    (hz: bodyHz, amp: 0.30)
                ]
                displayHz = deepAnchorHz
            } else {
                tones = [
                    (hz: bodyHz, amp: 0.74),
                    (hz: min(148.0, bodyHz * 1.55), amp: 0.26)
                ]
                displayHz = bodyHz
            }

        case .subtle:
            let gentlePulse = max(kickEnvelope * 0.74, subEnvelope * 0.56) + rhythmEnvelope * 0.24
            rawStrength = powf(min(1.0, gentlePulse), 1.15)
            transientEnergy = max(kickEnvelope, rhythmEnvelope * 0.7)
            let calmHz = 74.0 + normalizedBassPitch * 28.0 + Double(kickEnvelope) * 26.0 + lowResonanceLift * 0.6
            tones = [(hz: min(140.0, calmHz), amp: 1.0)]
            displayHz = min(140.0, calmHz)

        case .lyrics, .fullSong:
            break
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

        actuateUnsafe(ptr: ptr!, tones: tones, durationMs: pulseDurationMs, level: finalLevel, allowVocalFormants: false)
    }

    // MARK: - Ringtone Vibration Sync Synthesis

    /// Drives unmistakable, phone-style rhythmic trackpad vibrations locked 1:1 to an incoming call ringtone.
    func processRingtoneTick(frame: TactileFrame, userIntensity: Float, dt: Float = 0.010) {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        let ptr = motorPointer
        let activelyDucked = pointerPressed || (now < duckUntilTime)
        _isDucked = activelyDucked
        vocalSnapshot.active = false

        if activelyDucked || frame.isSilent {
            ringtoneEnvelope *= 0.68
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        // Snappy ringtone envelope: tight 8 ms chime attack, clean 32 ms decay between ring notes
        let target = frame.ringtoneEnergy > 0.08 ? min(1.0, frame.ringtoneEnergy + frame.ringtoneOnset * 0.35) : 0.0
        let coeff = target > ringtoneEnvelope ? (1.0 - expf(-dt / 0.008)) : (1.0 - expf(-dt / 0.032))
        ringtoneEnvelope += (target - ringtoneEnvelope) * coeff

        let effectiveIntensity = max(0.55, userIntensity) // Ensure incoming ringtones are clearly felt
        let finalLevel = applyPerceptualCurve(
            rawStrength: ringtoneEnvelope,
            transientEnergy: frame.ringtoneOnset,
            presetCap: 0.86,
            userIntensity: effectiveIntensity,
            envelopeGain: 1.0
        )

        if finalLevel < 0.04 || ptr == nil {
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        // Map ringtone melodic pitch smoothly into resonant phone-buzz sweet spot (110–208 Hz)
        let ringHz = 110.0 + Double(max(0, min(1, frame.ringtoneCentroidNorm))) * 96.0
        let subBuzzHz = max(72.0, ringHz * 0.62)
        let tones: [(hz: Double, amp: Double)] = [
            (hz: ringHz, amp: 0.64),
            (hz: subBuzzHz, amp: 0.36)
        ]

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = ringHz
        os_unfair_lock_unlock(&lock)

        actuateUnsafe(ptr: ptr!, tones: tones, durationMs: 13.0, level: finalLevel, allowVocalFormants: false)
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

    // MARK: - Multi-Finger 2-Texture Draw Mode

    func setDrawIntensity(_ intensity: Float) {
        os_unfair_lock_lock(&lock)
        drawIntensity = max(0.0, min(1.0, intensity))
        os_unfair_lock_unlock(&lock)
    }

    func setDrawSpectrumEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        drawSpectrumEnabled = enabled
        os_unfair_lock_unlock(&lock)
    }

    func startDrawMode(intensity: Float, texture: DrawTexture) {
        stopPitchSyncVocalLoop()

        os_unfair_lock_lock(&lock)
        if drawModeActive {
            drawIntensity = max(0.0, min(1.0, intensity))
            drawTexture = texture
            os_unfair_lock_unlock(&lock)
            return
        }
        drawModeActive = true
        drawIntensity = max(0.0, min(1.0, intensity))
        drawTexture = texture
        drawStrokeDistance = 0
        drawClickDistanceAccum = 0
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
            // Exact 16 ms tick matching V1 Regular Draw feel while preserving crisp Micro-Clicks intervals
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

    /// 2-texture multi-finger tactile synthesis (Exact V1 Regular + Crisp Micro-Clicks).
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
        let texture = drawTexture
        let wantSpectrum = drawSpectrumEnabled
        let usingMT = (now - lastMTFrameTime) < 0.35

        var activeCount = 0
        var totalSpeed: Float = 0
        var maxSpeed: Float = 0
        var totalSize: Float = 0

        if wantSpectrum {
            for b in 0..<drawVisualBars.count {
                drawVisualBars[b] *= 0.66
            }
        }

        if usingMT {
            for i in 0..<fingerSlots.count {
                let s = fingerSlots[i]
                guard s.active && (now - s.lastSeen) < 0.09 else { continue }
                activeCount += 1
                totalSpeed += s.speed
                if s.speed > maxSpeed { maxSpeed = s.speed }
                totalSize += s.size

                if wantSpectrum {
                    let centerBar = Int((s.x * Float(drawVisualBars.count - 1)).rounded())
                    let energy = min(1.0, max(0.18, s.speed * 0.72))
                    for offset in -2...2 {
                        let b = centerBar + offset
                        guard b >= 0 && b < drawVisualBars.count else { continue }
                        let falloff: Float = offset == 0 ? 1.0 : (abs(offset) == 1 ? 0.58 : 0.24)
                        drawVisualBars[b] = max(drawVisualBars[b], energy * falloff)
                    }
                }
            }
        } else {
            if (now - lastPointerDrawTime) < 0.08 && pointerDrawSpeed > 0.02 {
                activeCount = 1
                totalSpeed = pointerDrawSpeed
                maxSpeed = pointerDrawSpeed
                totalSize = 1.0
                if wantSpectrum {
                    let centerBar = Int((pointerDrawNormX * Float(drawVisualBars.count - 1)).rounded())
                    let energy = min(1.0, pointerDrawSpeed * 0.65)
                    for offset in -2...2 {
                        let b = centerBar + offset
                        guard b >= 0 && b < drawVisualBars.count else { continue }
                        let falloff: Float = offset == 0 ? 1.0 : (abs(offset) == 1 ? 0.55 : 0.22)
                        drawVisualBars[b] = max(drawVisualBars[b], energy * falloff)
                    }
                }
            } else {
                pointerDrawSpeed *= 0.45
            }
        }

        if activeCount == 0 && (now - drawLastActivityTime) > 0.45 {
            drawSmoothSpeed = 0
            drawClickDistanceAccum = 0
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            for b in 0..<drawVisualBars.count { drawVisualBars[b] = 0 }
            drawTimerRunning = false
            os_unfair_lock_unlock(&lock)

            drawTimer?.cancel()
            drawTimer = nil
            onDrawTelemetry?(DrawTelemetry(activeFingers: 0, outputLevel: 0, frequencyHz: 0, spectrum: Self.zeroDrawSpectrum))
            return
        }

        if activeCount == 0 || maxSpeed < 0.018 || intensity <= 0.005 {
            drawSmoothSpeed *= 0.35
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            let barsCopy = wantSpectrum ? drawVisualBars : Self.zeroDrawSpectrum
            os_unfair_lock_unlock(&lock)

            onDrawTelemetry?(DrawTelemetry(activeFingers: activeCount, outputLevel: 0, frequencyHz: 0, spectrum: barsCopy))
            return
        }

        let blendedSpeed = (maxSpeed * 0.68 + (totalSpeed / Float(activeCount)) * 0.32)
        drawSmoothSpeed += (blendedSpeed - drawSmoothSpeed) * 0.42
        let stepDist = Double(drawSmoothSpeed * dt)
        drawStrokeDistance += stepDist

        let avgSize = totalSize / Float(max(1, activeCount))
        let pressureWarmth = min(1.0, max(0.0, (avgSize - 0.6) / 2.2))
        let speedNorm = min(1.0, powf(drawSmoothSpeed / 1.85, 0.72))
        let fingerFullness: Float = min(1.22, 1.0 + Float(activeCount - 1) * 0.11)

        var tones: [(hz: Double, amp: Double)] = []
        var primaryHz: Double = 100.0
        var rawStroke: Float = 0
        var transientEnergy: Float = 0.35
        var durationMs: Double = 18.0
        var shouldFire = true

        switch texture {
        case .regular:
            // Exact V1 Regular Draw feel (16 ms tick, 13.5 ms slow / 18.0 ms fast durations, full grain & glide)
            let slowFactor = max(0.0, 1.0 - Double(drawSmoothSpeed / 0.55))
            let spatialGrain = 0.52 + 0.48 * sin(drawStrokeDistance * 165.0)
            let grainEnv = Float(1.0 - slowFactor * (1.0 - spatialGrain) * 0.65)

            let slowGrainHz = 148.0 + Double(min(1.0, drawSmoothSpeed * 2.2)) * 46.0
            let fastGlideHz = 76.0 + Double(speedNorm) * 74.0
            primaryHz = min(maxTactileHz, max(minTactileHz, (slowGrainHz * slowFactor + fastGlideHz * (1.0 - slowFactor)) - Double(pressureWarmth) * 18.0))

            tones = layeredDrawTones(primaryHz: primaryHz, activeCount: activeCount)
            rawStroke = min(1.0, (0.24 + speedNorm * 0.66 + pressureWarmth * 0.14) * grainEnv * fingerFullness)
            transientEnergy = Float(slowFactor) * 0.55 + speedNorm * 0.35
            durationMs = slowFactor > 0.45 ? 13.5 : 18.0

        case .microClicks:
            // Crisp discrete mechanical detent ticks triggered strictly at fixed spatial intervals
            let interval = activeCount >= 2 ? 0.025 : 0.032
            drawClickDistanceAccum += stepDist
            if drawClickDistanceAccum >= interval {
                drawClickDistanceAccum.formTruncatingRemainder(dividingBy: interval)
                primaryHz = min(206.0, max(168.0, 178.0 + Double(speedNorm) * 24.0 - Double(pressureWarmth) * 10.0))
                tones = [
                    (hz: primaryHz, amp: 0.78),
                    (hz: max(84.0, primaryHz * 0.52), amp: 0.22)
                ]
                rawStroke = min(1.0, (0.58 + speedNorm * 0.36) * fingerFullness)
                transientEnergy = 1.0
                durationMs = 9.0
                shouldFire = true
            } else {
                shouldFire = false
                rawStroke = 0
            }
        }

        let finalLevel = shouldFire
            ? applyPerceptualCurve(
                rawStrength: rawStroke,
                transientEnergy: transientEnergy,
                presetCap: 0.84,
                userIntensity: intensity,
                envelopeGain: 1.0
            )
            : 0.0

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = finalLevel >= 0.03 ? primaryHz : 0
        let barsCopy = wantSpectrum ? drawVisualBars : Self.zeroDrawSpectrum
        os_unfair_lock_unlock(&lock)

        if let ptr, shouldFire, finalLevel >= 0.03, !tones.isEmpty {
            actuateUnsafe(ptr: ptr, tones: tones, durationMs: durationMs, level: finalLevel, allowVocalFormants: false)
        }

        onDrawTelemetry?(DrawTelemetry(
            activeFingers: activeCount,
            outputLevel: min(1.0, finalLevel / 0.84),
            frequencyHz: finalLevel >= 0.03 ? primaryHz : 0,
            spectrum: barsCopy
        ))
    }

    private func layeredDrawTones(primaryHz: Double, activeCount: Int) -> [(hz: Double, amp: Double)] {
        if activeCount >= 3 {
            return [
                (hz: max(62.0, primaryHz * 0.68), amp: 0.44),
                (hz: primaryHz, amp: 0.36),
                (hz: min(210.0, primaryHz * 1.38), amp: 0.20)
            ]
        } else if activeCount == 2 {
            return [
                (hz: max(64.0, primaryHz * 0.78), amp: 0.54),
                (hz: min(208.0, primaryHz * 1.24), amp: 0.46)
            ]
        } else {
            return [
                (hz: primaryHz, amp: 0.82),
                (hz: min(210.0, primaryHz * 1.22), amp: 0.18)
            ]
        }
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
                // Authentic mini pitch-synchronous vocal vowel sweep ("oh → ah")
                for step in 0..<8 {
                    let frac = Double(step) / 7.0
                    let f1 = 420.0 + frac * 310.0
                    let f2 = 950.0 + frac * 620.0
                    let f3 = 2500.0 + frac * 320.0
                    self.actuateIfOpen(
                        tones: [(hz: f1, amp: 0.30), (hz: f2, amp: 0.52), (hz: f3, amp: 0.18)],
                        durationMs: 6.2,
                        level: 0.58 * scale,
                        allowVocalFormants: true
                    )
                    usleep(6_200)
                }

            case .fullSong:
                self.actuateIfOpen(
                    tones: [(hz: 72, amp: 0.48), (hz: 520, amp: 0.24), (hz: 1480, amp: 0.28)],
                    durationMs: 20,
                    level: 0.64 * scale,
                    allowVocalFormants: true
                )

            case .subtle:
                self.actuateIfOpen(tones: [(hz: 96, amp: 1.0)], durationMs: 16, level: 0.34 * scale)
            }
        }
    }

    func playFourFingerConfirmation(turningOn: Bool, intensity: Float) {
        guard isAvailable else { return }
        let scale = max(0.32, min(0.70, 0.32 + 0.42 * powf(max(0, min(1, intensity)), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let hz: Double = turningOn ? 128.0 : 82.0
            self?.actuateIfOpen(tones: [(hz: hz, amp: 1.0)], durationMs: 15, level: 0.42 * scale)
        }
    }

    func playDrawConfirmation(enabled: Bool, intensity: Float, texture: DrawTexture) {
        guard isAvailable else { return }

        let scale = max(0.30, min(0.75, 0.32 + 0.46 * powf(max(0, min(1, intensity)), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if !enabled {
                self.actuateIfOpen(tones: [(hz: 86, amp: 1.0)], durationMs: 14, level: 0.30 * scale)
                return
            }

            // Signature tactile preview matching the chosen Draw texture
            switch texture {
            case .regular:
                self.actuateIfOpen(tones: [(hz: 138, amp: 1.0)], durationMs: 12, level: 0.38 * scale)
                usleep(36_000)
                self.actuateIfOpen(tones: [(hz: 178, amp: 1.0)], durationMs: 12, level: 0.44 * scale)

            case .microClicks:
                for _ in 0..<3 {
                    self.actuateIfOpen(tones: [(hz: 188, amp: 0.8), (hz: 96, amp: 0.2)], durationMs: 9.0, level: 0.56 * scale)
                    usleep(36_000)
                }
            }
        }
    }

    func playAppFocusConfirmation(enabled: Bool, intensity: Float) {
        guard isAvailable else { return }
        let scale = max(0.30, min(0.68, 0.32 + 0.42 * powf(max(0, min(1, intensity)), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if enabled {
                self.actuateIfOpen(tones: [(hz: 164, amp: 0.78), (hz: 92, amp: 0.22)], durationMs: 11, level: 0.44 * scale)
            } else {
                self.actuateIfOpen(tones: [(hz: 96, amp: 1.0)], durationMs: 12, level: 0.32 * scale)
            }
        }
    }

    // MARK: - Low-Level Safe Actuation (adapted from nospeaker.swift)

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
        let maxHz = allowVocalFormants ? maxVocalHz : maxTactileHz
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
