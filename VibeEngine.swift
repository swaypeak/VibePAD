// VibeEngine.swift
// VibePAD V4 — VibeEngine: Native Force Touch Trackpad Tactile Engine
//
// Evolved from os6/nospeaker's MultitouchSupport.framework haptic bridge (MIT License) into
// SwayPeak's real-time tactile architecture featuring:
// - 6 refined presets (Bass Only, Rhythm + Bass, Cinema, Velvet Voice Lyrics, Full Song, Subtle)
// - Drop-Bloom energy-contrast swell synchronization (paired with VibeLightEngine)
// - Live Mic Clap / Tap-Beat tactile ripples
// - 4-Texture Silent Multi-Finger Draw Synth (Regular, Micro-Clicks, Strings, Elastic)
// - Independent Mac Haptics intensity curve & live meter telemetry
// - Intrinsic Ringtone Sync, Velvet Fade-In, Click/Drag Auto-Ducking, 4-Finger Tap Detector
// - Direct CoreFoundation actuation builder (eliminates Swift dictionary bridging in hot paths)
// - Strict finite + clamp hardware safety invariants (hardMaxLevel <= 0.90, Lyrics <= 0.48,
//   normalized tone amplitudes == 1.0, 60–215 Hz tactile / <= 2,420 Hz Velvet Voice, clean close).

import AppKit
import CoreFoundation
import Darwin
import Foundation
import IOKit
import QuartzCore

// MARK: - Finite & Clamp Safety Helpers

@inline(__always)
func vibeSanitizeFloat(_ value: Float, min lo: Float, max hi: Float, fallback: Float = 0) -> Float {
    guard value.isFinite else { return fallback }
    if value < lo { return lo }
    if value > hi { return hi }
    return value
}

@inline(__always)
func vibeSanitizeDouble(_ value: Double, min lo: Double, max hi: Double, fallback: Double = 0) -> Double {
    guard value.isFinite else { return fallback }
    if value < lo { return lo }
    if value > hi { return hi }
    return value
}

// MARK: - Feel Presets

enum FeelPreset: String, CaseIterable, Identifiable, Sendable {
    case bassOnly   = "bassOnly"
    case rhythmBass = "rhythmBass"
    case cinema     = "cinema"
    case lyrics     = "lyrics"
    case fullSong   = "fullSong"
    case subtle     = "subtle"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> FeelPreset {
        guard let raw else { return .bassOnly }
        if raw == "lyricFeel" { return .lyrics }
        if raw == "rhythm" { return .rhythmBass }
        return FeelPreset(rawValue: raw) ?? .bassOnly
    }

    var title: String {
        switch self {
        case .bassOnly:   return "Bass Only"
        case .rhythmBass: return "Rhythm + Bass"
        case .cinema:     return "Cinema"
        case .lyrics:     return "Lyrics"
        case .fullSong:   return "Full Song"
        case .subtle:     return "Subtle"
        }
    }

    var subtitle: String {
        switch self {
        case .bassOnly:   return "Deep kicks & 808s"
        case .rhythmBass: return "Deep bass + crisp groove"
        case .cinema:     return "LFE rumble & action impacts"
        case .lyrics:     return "Soft, warm vocal articulation"
        case .fullSong:   return "Warm vocals + bass + beat"
        case .subtle:     return "Soft background pulse"
        }
    }

    /// Maximum safe actuator output ceiling for this preset (strictly <= 0.90).
    /// Lyrics stays strictly <= 0.48 so the trackpad glass radiates soft, rattle-free acoustic speech.
    var maxStrengthCap: Float {
        switch self {
        case .bassOnly:   return 0.88
        case .rhythmBass: return 0.88
        case .cinema:     return 0.90
        case .lyrics:     return 0.48
        case .fullSong:   return 0.84
        case .subtle:     return 0.52
        }
    }

    /// Whether AudioAnalyzer runs stereo Mid/Side 12 kHz LPC vocal formant & pitch extraction.
    var needsVocalDSP: Bool {
        self == .lyrics || self == .fullSong
    }

    /// Whether AudioAnalyzer runs Cinema IMAX LFE + dialog-rejection DSP.
    var needsCinemaDSP: Bool {
        self == .cinema
    }

    /// Whether VibeEngine runs the pitch-synchronous glottal vocal synthesizer loop.
    var usesPitchSyncVocalEngine: Bool {
        self == .lyrics || self == .fullSong
    }
}

// MARK: - 4 Multi-Finger Silent Tactile Draw Textures (Strictly 60–215 Hz)

enum DrawTexture: String, CaseIterable, Identifiable, Sendable {
    case regular     = "regular"
    case microClicks = "microClicks"
    case strings     = "strings"
    case elastic     = "elastic"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> DrawTexture {
        guard let raw else { return .regular }
        return DrawTexture(rawValue: raw) ?? .regular
    }

    var title: String {
        switch self {
        case .regular:     return "Regular"
        case .microClicks: return "Micro-Clicks"
        case .strings:     return "Strings"
        case .elastic:     return "Elastic"
        }
    }

    var shortDescription: String {
        switch self {
        case .regular:     return "Adaptive pencil grain & glide"
        case .microClicks: return "Crisp mechanical distance ticks"
        case .strings:     return "Strum 8 silent deep bass strings"
        case .elastic:     return "Pull tension ticks + release snap"
        }
    }
}

// MARK: - Mac System Micro-Haptic Kinds (Zero Permissions, Zero Polling)

enum MacHapticKind: Sendable {
    case spaceSwipe
    case volumeStep(up: Bool, level: Float)
    case brightnessStep(up: Bool, level: Float)
    case muteToggle(muted: Bool)
    case appSwitch
    case sliderPreview

    var shortBadge: String {
        switch self {
        case .spaceSwipe:     return "SPACE"
        case .volumeStep:     return "VOL"
        case .brightnessStep: return "BRIGHT"
        case .muteToggle:     return "MUTE"
        case .appSwitch:      return "APP"
        case .sliderPreview:  return "PREVIEW"
        }
    }
}

// MARK: - Tactile & Optical Frame (Single-Pass AudioAnalyzer -> VibeEngine + VibeLightEngine)

struct TactileFrame: Sendable {
    var subBass: Float = 0             // 28–86 Hz sustained energy (0...1)
    var kickEnergy: Float = 0          // 86–175 Hz punch energy (0...1)
    var rhythmEnergy: Float = 0        // 175–420 Hz snare/clap body (0...1)
    var midHarmony: Float = 0          // 240–2,200 Hz warm melodic harmonics for VibeLightEngine (0...1)
    var kickOnset: Float = 0           // Kick transient impulse (0...1)
    var rhythmOnset: Float = 0         // Percussive rhythm impulse (0...1)
    var bassCentroidHz: Double = 78    // Musical low-end centroid

    // V4 Drop-Bloom & Live Mic Clap/Tap triggers (synchronized across VibeEngine + VibeLightEngine)
    var dropBloom: Float = 0           // Rolling ~2.5 s contrast bass-drop bloom (0...1)
    var clapOnset: Float = 0           // Live Mic clap / snap / desk-tap trigger (0...1)
    var isLiveMic: Bool = false        // True when sourced from CoreAudio Live Mic input
    var isCalibratingMic: Bool = false // True during 0.5 s Live Mic room noise-floor calibration

    // Cinema IMAX / DualSense fields (populated in Cinema mode)
    var cinemaLFE: Float = 0           // 26–78 Hz deep dialog-gated LFE rumble (0...1)
    var cinemaImpact: Float = 0        // 45–155 Hz sharp physical shockwave impulse (0...1)
    var cinemaDialogMask: Float = 1.0  // Active speech gate (drops near 0 on casual talking)

    // Velvet Voice Vocal Articulation fields (populated in Lyrics, Full Song, or Keyboard Vocal Glow)
    var vocalEnergy: Float = 0         // Isolated center-vocal energy (0...1)
    var syllableOnset: Float = 0       // Syllabic / word-start impulse (0...1)
    var vocalTonality: Float = 0       // Harmonicity / vocal confidence (0...1)
    var vocalPitchHz: Double = 165     // Exact Boersma/Comb pitch f0 (85–390 Hz)
    var isVoiced: Bool = false         // True on sung vowels/voiced phonemes
    var consonantEnergy: Float = 0     // Soft airy consonant energy (s/t/sh/k/ch/f) (0...1)
    var consonantHz: Double = 2050     // Warm airy consonant centroid (1,650–2,340 Hz)
    var f1Hz: Double = 500             // LPC 1st vocal formant (235–920 Hz)
    var f2Hz: Double = 1550            // LPC 2nd vocal formant (620–2,320 Hz warm cap)
    var f3Hz: Double = 2350            // Reserved (retired from actuation for soft voice)
    var f1Amp: Float = 0.55            // LPC F1 resonance gain
    var f2Amp: Float = 0.45            // LPC F2 resonance gain
    var f3Amp: Float = 0.0             // 0.0 in Velvet Voice (eliminates 3–4 kHz screech)

    // Ringtone Sync fields (populated when an incoming call is ringing)
    var ringtoneEnergy: Float = 0      // Targeted ringtone envelope (0...1)
    var ringtoneCentroidNorm: Float = 0.5 // Ringtone pitch contour (0...1)
    var ringtoneOnset: Float = 0       // Chime/trill transient (0...1)

    var spectrum: [Float] = Array(repeating: 0, count: 21)
    var isSilent: Bool = true
}

// MARK: - Draw Mode Telemetry (Multi-Finger Touch -> UI)

struct DrawTelemetry: Sendable {
    var activeFingers: Int = 0
    var outputLevel: Float = 0
    var frequencyHz: Double = 0
    var spectrum: [Float] = Array(repeating: 0, count: 21)
}

// MARK: - Actuation Safety Verification Result (Testing & Invariant Enforcement)

struct SanitizedActuation: Sendable {
    let tones: [(hz: Double, amp: Double)]
    let durationMs: Double
    let level: Float
}

// MARK: - Zero-Allocation Fixed-Capacity Touch & Vocal Structs

private struct FingerSlot {
    var active: Bool = false
    var identifier: Int32 = 0
    var x: Float = 0
    var y: Float = 0
    var prevX: Float = 0
    var prevY: Float = 0
    var anchorX: Float = 0
    var anchorY: Float = 0
    var maxStretch: Float = 0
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

/// Snapshot consumed by the high-precision pitch-synchronous Velvet Voice vocal thread.
private struct VocalVoiceSnapshot {
    var active: Bool = false
    var isFullSong: Bool = false
    var voiced: Bool = false
    var onsetSeq: UInt64 = 0
    var f0: Double = 165.0
    var f1: Double = 500.0
    var f2: Double = 1550.0
    var amp1: Double = 0.55
    var amp2: Double = 0.45
    var consonantHz: Double = 2050.0
    var consonantLevel: Float = 0.0
    var vocalLevel: Float = 0.0
    var lowAnchorHz: Double = 78.0
    var lowAnchorStrength: Float = 0.0
    var updatedAt: CFTimeInterval = 0.0
}

// MARK: - Pre-Interned CoreFoundation Actuation Keys (Zero Swift Dictionary Bridging Overhead)

private enum ActuationCFKeys {
    nonisolated(unsafe) static let type: UnsafeRawPointer         = UnsafeRawPointer(Unmanaged.passRetained("Type" as CFString).toOpaque())
    nonisolated(unsafe) static let sine: UnsafeRawPointer         = UnsafeRawPointer(Unmanaged.passRetained("Sine" as CFString).toOpaque())
    nonisolated(unsafe) static let gaussian: UnsafeRawPointer     = UnsafeRawPointer(Unmanaged.passRetained("Gaussian" as CFString).toOpaque())
    nonisolated(unsafe) static let amplitude: UnsafeRawPointer    = UnsafeRawPointer(Unmanaged.passRetained("Amplitude" as CFString).toOpaque())
    nonisolated(unsafe) static let durationMS: UnsafeRawPointer   = UnsafeRawPointer(Unmanaged.passRetained("DurationMS" as CFString).toOpaque())
    nonisolated(unsafe) static let delayMS: UnsafeRawPointer      = UnsafeRawPointer(Unmanaged.passRetained("DelayMS" as CFString).toOpaque())
    nonisolated(unsafe) static let frequencykHz: UnsafeRawPointer = UnsafeRawPointer(Unmanaged.passRetained("FrequencykHz" as CFString).toOpaque())
    nonisolated(unsafe) static let baseWaveform: UnsafeRawPointer = UnsafeRawPointer(Unmanaged.passRetained("BaseWaveform" as CFString).toOpaque())
    nonisolated(unsafe) static let tones: UnsafeRawPointer        = UnsafeRawPointer(Unmanaged.passRetained("Tones" as CFString).toOpaque())
    nonisolated(unsafe) static let zeroNum: UnsafeRawPointer = {
        var zero: Double = 0.0
        let num = CFNumberCreate(kCFAllocatorDefault, .float64Type, &zero)!
        return UnsafeRawPointer(Unmanaged.passRetained(num).toOpaque())
    }()
}

// MARK: - Thread-Safe Registry for C MultitouchSupport Callback

private final class TouchCallbackRegistry: @unchecked Sendable {
    static let shared = TouchCallbackRegistry()
    private var lock = os_unfair_lock()
    private weak var engine: VibeEngine?

    func register(_ engine: VibeEngine) {
        os_unfair_lock_lock(&lock)
        self.engine = engine
        os_unfair_lock_unlock(&lock)
    }

    func unregister(_ engine: VibeEngine) {
        os_unfair_lock_lock(&lock)
        if self.engine === engine { self.engine = nil }
        os_unfair_lock_unlock(&lock)
    }

    var current: VibeEngine? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return engine
    }
}

// MARK: - VibeEngine (Force Touch Tactile Synthesis Engine)

final class VibeEngine: @unchecked Sendable {

    // Private MultitouchSupport C function signatures (adapted from os6/nospeaker)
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
    static let hardMaxLevel: Float = 0.90
    static let minTactileHz: Double = 60.0
    static let maxTactileHz: Double = 215.0    // Strict silent tactile cap
    static let maxVocalHz: Double = 2420.0     // Warm Velvet Voice ceiling (zero 2.5–4.2 kHz harshness)
    static let minPulseMs: Double = 3.0
    static let maxPulseMs: Double = 40.0

    // High-resolution Mach clock conversion for pitch-synchronous vocal pulse scheduling
    private let ticksPerSecond: Double

    private var lock = os_unfair_lock()
    private var motor: CFTypeRef?
    private var motorPointer: UnsafeMutableRawPointer?
    private var motorDeviceID: UInt64 = 0
    private var deviceList: CFArray?
    private(set) var isBuiltInTrackpad: Bool = false
    private(set) var statusMessage: String?

    // Music, Cinema, Drop-Bloom, Clap & Velvet Voice envelopes
    private var kickEnvelope: Float = 0
    private var rhythmEnvelope: Float = 0
    private var subEnvelope: Float = 0
    private var dropBloomEnvelope: Float = 0
    private var cinemaLFEEnvelope: Float = 0
    private var cinemaImpactEnvelope: Float = 0
    private var vocalEnvelope: Float = 0
    private var syllableEnvelope: Float = 0
    private var ringtoneEnvelope: Float = 0
    private var kickPitchPhase: Double = 0
    private var lastClapRippleTime: CFTimeInterval = 0
    private var wasVocalVoiced: Bool = false
    private var vocalOnsetSeq: UInt64 = 0
    private var smoothF0: Double = 165.0
    private var smoothF1: Double = 500.0
    private var smoothF2: Double = 1480.0
    private var envelopesSettledSilent: Bool = true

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
    private var _lastDropBloom: Float = 0

    // Mouse / Force Touch click-and-drag monitors
    private var globalMonitor: Any?
    private var localMonitor: Any?

    // MARK: Shared MultitouchSupport Stream State (Draw Mode + 4-Finger Tap)
    private var mtCallbacksRegistered: Bool = false
    private var mtRegisteredDevices: [UnsafeMutableRawPointer] = []

    // Draw Mode state (4 silent textures: Regular, Micro-Clicks, Strings, Elastic)
    private static let zeroDrawSpectrum: [Float] = Array(repeating: 0, count: 21)
    private static let stringPositions: [Float] = [0.11, 0.22, 0.33, 0.44, 0.56, 0.67, 0.78, 0.89]
    private static let stringFrequenciesHz: [Double] = [65.0, 82.0, 98.0, 116.0, 136.0, 158.0, 180.0, 204.0]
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
    private var prevPointerDrawNormX: Float = 0.5
    private var drawStrokeDistance: Double = 0
    private var drawClickDistanceAccum: Double = 0
    private var drawElasticAccum: Double = 0
    private var pendingStringHz: Double = 0
    private var pendingStringVel: Float = 0
    private var pendingStringIndex: Int = -1
    private var pendingElasticSnap: Float = 0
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

    // Callbacks
    var onDrawTelemetry: (@Sendable (DrawTelemetry) -> Void)?
    var onFourFingerTap: (@Sendable () -> Void)?
    /// Reports (normalizedLevel 0...1, hz, shortBadge) whenever a Mac Haptic detent fires for its dedicated meter.
    var onMacHapticPulse: (@Sendable (Float, Double, String) -> Void)?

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

    var liveTelemetry: (hz: Double, level: Float, ducked: Bool, dropBloom: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return (_lastFrequencyHz, _lastOutputLevel, _isDucked, _lastDropBloom)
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

    // MARK: - Pure Safety Validator (Production + Unit/Fuzz Testing)

    static func sanitizeActuation(
        tones: [(hz: Double, amp: Double)],
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) -> SanitizedActuation? {
        guard !tones.isEmpty else { return nil }

        let safeMs = vibeSanitizeDouble(durationMs, min: minPulseMs, max: maxPulseMs, fallback: 10.0)
        let safeLevel = vibeSanitizeFloat(level, min: 0.0, max: hardMaxLevel, fallback: 0.0)
        guard safeLevel > 0.0001 else { return nil }

        let maxHz = allowVocalFormants ? maxVocalHz : maxTactileHz
        var cleanTones: [(hz: Double, amp: Double)] = []
        cleanTones.reserveCapacity(tones.count)
        var ampSum = 0.0

        for tone in tones {
            let safeHz = vibeSanitizeDouble(tone.hz, min: minTactileHz, max: maxHz, fallback: 80.0)
            let safeAmp = vibeSanitizeDouble(tone.amp, min: 0.0, max: 100.0, fallback: 0.0)
            if safeAmp > 0 {
                cleanTones.append((hz: safeHz, amp: safeAmp))
                ampSum += safeAmp
            }
        }
        guard !cleanTones.isEmpty, ampSum > 1e-6 else { return nil }

        let invSum = 1.0 / ampSum
        for i in 0..<cleanTones.count {
            cleanTones[i].amp *= invSum
        }
        return SanitizedActuation(tones: cleanTones, durationMs: safeMs, level: safeLevel)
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
        _lastDropBloom = 0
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
        dropBloomEnvelope = 0
        cinemaLFEEnvelope = 0
        cinemaImpactEnvelope = 0
        vocalEnvelope = 0
        syllableEnvelope = 0
        ringtoneEnvelope = 0
        kickPitchPhase = 0
        wasVocalVoiced = false
        vocalSnapshot = VocalVoiceSnapshot()
        wasFrameSilent = true
        envelopesSettledSilent = true
        silenceStartTime = CACurrentMediaTime()
        fadeInProgress = velvetFadeInEnabled ? 0.0 : 1.0
        _lastFrequencyHz = 0
        _lastOutputLevel = 0
        _lastDropBloom = 0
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
        drawElasticAccum = 0
        pendingStringHz = 0
        pendingStringVel = 0
        pendingStringIndex = -1
        pendingElasticSnap = 0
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
        let u = vibeSanitizeFloat(userIntensity, min: 0.0, max: 1.0)
        let raw = vibeSanitizeFloat(rawStrength, min: 0.0, max: 1.0)
        let trans = vibeSanitizeFloat(transientEnergy, min: 0.0, max: 1.0)
        let cap = vibeSanitizeFloat(presetCap, min: 0.0, max: Self.hardMaxLevel)
        let env = vibeSanitizeFloat(envelopeGain, min: 0.0, max: 1.25)

        guard u > 0.005, raw > 0.030, env > 0.005 else { return 0.0 }

        let perceptualGain: Float = 0.20 + 0.80 * powf(u, 0.66)
        let lowRangeFactor = max(0.0, 1.0 - (u / 0.55))
        let transientBoost: Float = 1.0 + lowRangeFactor * 0.44 * min(1.0, trans * 1.25)

        let shapedStrength = min(1.0, raw * transientBoost)
        let scaled = shapedStrength * cap * perceptualGain

        let activityFactor = min(1.0, (raw - 0.030) * 2.8)
        let minFloor = (0.095 + 0.055 * min(1.0, u * 3.5)) * activityFactor * (0.65 + 0.35 * trans)

        let lifted = max(scaled, minFloor)
        return vibeSanitizeFloat(lifted * env, min: 0.0, max: min(cap, Self.hardMaxLevel))
    }

    // MARK: - Dedicated Pitch-Synchronous Velvet Voice Thread (0% Idle CPU)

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

    private func runPitchSyncVocalLoop() {
        var idleSince: CFTimeInterval = 0
        var nextFireTick = mach_absolute_time()

        var hadActivePulse = false
        var lastOnsetSeq: UInt64 = 0
        var curF0: Double = 165.0
        var curF1: Double = 500.0
        var curF2: Double = 1480.0
        var curLevel: Float = 0.0
        var lastStepSec: Double = 0.006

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
            let silent = !snap.active || stale || ducked || (snap.vocalLevel < 0.025 && snap.consonantLevel < 0.022)
            if silent {
                hadActivePulse = false
                curLevel *= 0.5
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
                if snap.voiced && snap.vocalLevel >= 0.025 {
                    if !hadActivePulse || snap.onsetSeq != lastOnsetSeq {
                        curF0 = snap.f0
                        curF1 = snap.f1
                        curF2 = snap.f2
                        curLevel = hadActivePulse ? max(curLevel, snap.vocalLevel * 0.72) : (snap.vocalLevel * 0.62)
                        lastOnsetSeq = snap.onsetSeq
                        hadActivePulse = true
                    } else {
                        let freqAlpha = 1.0 - exp(-lastStepSec / 0.024)
                        let maxDF0 = max(6.0, lastStepSec * 2400.0)
                        let maxDF1 = max(18.0, lastStepSec * 6500.0)
                        let maxDF2 = max(32.0, lastStepSec * 11500.0)
                        curF0 += max(-maxDF0, min(maxDF0, (snap.f0 - curF0) * freqAlpha))
                        curF1 += max(-maxDF1, min(maxDF1, (snap.f1 - curF1) * freqAlpha))
                        curF2 += max(-maxDF2, min(maxDF2, (snap.f2 - curF2) * freqAlpha))

                        let lvlTau = snap.vocalLevel > curLevel ? 0.008 : 0.016
                        let lvlAlpha = Float(1.0 - exp(-lastStepSec / lvlTau))
                        curLevel += (snap.vocalLevel - curLevel) * lvlAlpha
                    }

                    let clampedF0 = vibeSanitizeDouble(curF0, min: 85.0, max: 340.0, fallback: 165.0)
                    let period = 1.0 / clampedF0
                    let ms = min(15.0, max(3.4, period * 1360.0))

                    let safeF1 = vibeSanitizeDouble(curF1, min: 235.0, max: 920.0, fallback: 500.0)
                    let safeF2 = vibeSanitizeDouble(curF2, min: 620.0, max: 2320.0, fallback: 1480.0)

                    let f1W = max(0.24, snap.amp1 * 0.96)
                    let f2Tilt = 1.40 + 0.55 * min(1.0, max(0.0, (safeF2 - 750.0) / 1550.0))
                    let f2W = max(0.26, snap.amp2 * f2Tilt)

                    if snap.isFullSong && snap.lowAnchorStrength > 0.14 {
                        let lowW = Double(0.38 + snap.lowAnchorStrength * 0.34)
                        actuate3Unsafe(
                            ptr: ptr,
                            h1: snap.lowAnchorHz, a1: lowW,
                            h2: safeF1, a2: f1W * 0.72,
                            h3: safeF2, a3: f2W * 0.68,
                            durationMs: ms,
                            level: curLevel,
                            allowVocalFormants: true
                        )
                    } else {
                        let chestHz = max(115.0, min(260.0, clampedF0))
                        actuate3Unsafe(
                            ptr: ptr,
                            h1: chestHz, a1: 0.16,
                            h2: safeF1, a2: f1W,
                            h3: safeF2, a3: f2W,
                            durationMs: ms,
                            level: min(FeelPreset.lyrics.maxStrengthCap, curLevel),
                            allowVocalFormants: true
                        )
                    }
                    return period
                } else if snap.consonantLevel >= 0.022 {
                    hadActivePulse = false
                    let cHz = vibeSanitizeDouble(snap.consonantHz, min: 1650.0, max: 2350.0, fallback: 2050.0)
                    let jitter = Double.random(in: -35.0...35.0)
                    actuate2Unsafe(
                        ptr: ptr,
                        h1: max(1550.0, cHz - 85.0 + jitter), a1: 0.50,
                        h2: min(2400.0, cHz + 85.0 - jitter), a2: 0.50,
                        durationMs: 6.2,
                        level: min(0.15, snap.consonantLevel),
                        allowVocalFormants: true
                    )
                    return 0.0052
                } else {
                    hadActivePulse = false
                    return 0.008
                }
            }
            lastStepSec = stepSec

            let stepTicks = UInt64(stepSec * ticksPerSecond)
            let nowTicks = mach_absolute_time()
            nextFireTick = max(nowTicks + UInt64(0.001 * ticksPerSecond), nextFireTick + stepTicks)
            if nextFireTick > nowTicks + UInt64(0.025 * ticksPerSecond) {
                nextFireTick = nowTicks + stepTicks
            }
            waitUntilMach(nextFireTick)
        }
    }

    // MARK: - Musical Tactile, Drop-Bloom & Live Mic Clap Processing (100 Hz / 10 ms DSP Hop)

    func processTick(frame: TactileFrame, preset: FeelPreset, userIntensity: Float, dt: Float = 0.010) {
        let now = CACurrentMediaTime()
        let safeDt = vibeSanitizeFloat(dt, min: 0.001, max: 0.050, fallback: 0.010)
        let safeIntensity = vibeSanitizeFloat(userIntensity, min: 0.0, max: 1.0)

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
            _lastDropBloom = 0
            os_unfair_lock_unlock(&lock)
            return
        } else {
            duckGain = min(1.0, duckGain + safeDt / 0.14)
        }

        if frame.isSilent || frame.isCalibratingMic || safeIntensity <= 0.005 {
            if !wasFrameSilent {
                wasFrameSilent = true
                silenceStartTime = now
            }
            if !envelopesSettledSilent {
                kickEnvelope *= 0.78
                rhythmEnvelope *= 0.72
                subEnvelope *= 0.80
                dropBloomEnvelope *= 0.82
                cinemaLFEEnvelope *= 0.84
                cinemaImpactEnvelope *= 0.72
                vocalEnvelope *= 0.78
                syllableEnvelope *= 0.72
                let maxEnv = max(
                    max(kickEnvelope, rhythmEnvelope),
                    max(max(subEnvelope, dropBloomEnvelope), max(cinemaLFEEnvelope, max(cinemaImpactEnvelope, vocalEnvelope)))
                )
                if maxEnv < 1e-4 {
                    kickEnvelope = 0; rhythmEnvelope = 0; subEnvelope = 0
                    dropBloomEnvelope = 0; cinemaLFEEnvelope = 0; cinemaImpactEnvelope = 0
                    vocalEnvelope = 0; syllableEnvelope = 0
                    envelopesSettledSilent = true
                }
            }
            wasVocalVoiced = false
            vocalSnapshot.active = false
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            _lastDropBloom = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        envelopesSettledSilent = false
        if wasFrameSilent {
            wasFrameSilent = false
            if velvetFadeInEnabled && (now - silenceStartTime) >= 0.45 {
                fadeInProgress = 0.0
            }
        }

        let velvetGain: Float
        if velvetFadeInEnabled && fadeInProgress < 1.0 {
            fadeInProgress = min(1.0, fadeInProgress + safeDt / 0.35)
            velvetGain = 1.0 - powf(1.0 - fadeInProgress, 2.4)
        } else {
            velvetGain = 1.0
        }

        // Sanitize all frame metrics before envelope math
        let fSub         = vibeSanitizeFloat(frame.subBass, min: 0, max: 1)
        let fKick        = vibeSanitizeFloat(frame.kickEnergy, min: 0, max: 1)
        let fRhythm      = vibeSanitizeFloat(frame.rhythmEnergy, min: 0, max: 1)
        let fKickOnset   = vibeSanitizeFloat(frame.kickOnset, min: 0, max: 1)
        let fRhythmOnset = vibeSanitizeFloat(frame.rhythmOnset, min: 0, max: 1)
        let fDropBloom   = vibeSanitizeFloat(frame.dropBloom, min: 0, max: 1)
        let fClapOnset   = vibeSanitizeFloat(frame.clapOnset, min: 0, max: 1)
        let fCinemaLFE   = vibeSanitizeFloat(frame.cinemaLFE, min: 0, max: 1)
        let fCinemaImp   = vibeSanitizeFloat(frame.cinemaImpact, min: 0, max: 1)
        let fVocal       = vibeSanitizeFloat(frame.vocalEnergy, min: 0, max: 1)
        let fSyllable    = vibeSanitizeFloat(frame.syllableOnset, min: 0, max: 1)
        let fConsonant   = vibeSanitizeFloat(frame.consonantEnergy, min: 0, max: 1)
        let fBassCentHz  = vibeSanitizeDouble(frame.bassCentroidHz, min: 30, max: 220, fallback: 78)

        // Priority Live Mic Clap / Tap-Beat Ripple (crisp tactile ripple synchronized with VibeLightEngine!)
        if frame.isLiveMic && fClapOnset > 0.25 && (now - lastClapRippleTime) > 0.14 {
            lastClapRippleTime = now
            let rippleLevel = applyPerceptualCurve(
                rawStrength: min(1.0, 0.56 + fClapOnset * 0.44),
                transientEnergy: 1.0,
                presetCap: min(0.86, max(0.64, preset.maxStrengthCap)),
                userIntensity: safeIntensity,
                envelopeGain: duckGain
            )
            if rippleLevel >= 0.03, let ptr {
                _lastOutputLevel = rippleLevel
                _lastFrequencyHz = 168.0
                _lastDropBloom = 0
                os_unfair_lock_unlock(&lock)
                actuate2Unsafe(
                    ptr: ptr,
                    h1: 168.0, a1: 0.64,
                    h2: 84.0, a2: 0.36,
                    durationMs: 14.0,
                    level: rippleLevel,
                    allowVocalFormants: false
                )
                return
            }
        }

        // 1. Update refined envelopes (V4 tightened phase locking + Drop-Bloom swell)
        if fKickOnset > kickEnvelope {
            if fKickOnset > kickEnvelope * 0.85 || kickEnvelope < 0.22 {
                kickPitchPhase = 0.0
            }
            kickEnvelope = min(1.0, fKickOnset)
        } else {
            kickEnvelope *= expf(-safeDt / 0.042)
            kickPitchPhase += Double(safeDt)
        }

        if fRhythmOnset > rhythmEnvelope {
            rhythmEnvelope = min(1.0, fRhythmOnset)
        } else {
            rhythmEnvelope *= expf(-safeDt / 0.024)
        }

        let subTarget = powf(fSub, 1.20)
        let subCoeff = subTarget > subEnvelope ? (1.0 - expf(-safeDt / 0.013)) : (1.0 - expf(-safeDt / 0.068))
        subEnvelope += (subTarget - subEnvelope) * subCoeff

        // Drop-Bloom envelope: smooth ~1.18x tactile swell on bass drops after quiet bridges
        let bloomCoeff = fDropBloom > dropBloomEnvelope ? (1.0 - expf(-safeDt / 0.018)) : (1.0 - expf(-safeDt / 0.380))
        dropBloomEnvelope += (fDropBloom - dropBloomEnvelope) * bloomCoeff
        let dropBloomBoost: Float = 1.0 + dropBloomEnvelope * 0.18
        _lastDropBloom = dropBloomEnvelope

        // Cinema LFE + impact envelopes
        let lfeTarget = powf(fCinemaLFE, 1.12)
        let lfeCoeff = lfeTarget > cinemaLFEEnvelope ? (1.0 - expf(-safeDt / 0.016)) : (1.0 - expf(-safeDt / 0.095))
        cinemaLFEEnvelope += (lfeTarget - cinemaLFEEnvelope) * lfeCoeff

        if fCinemaImp > cinemaImpactEnvelope {
            cinemaImpactEnvelope = min(1.0, fCinemaImp)
            if preset == .cinema { kickPitchPhase = 0.0 }
        } else {
            cinemaImpactEnvelope *= expf(-safeDt / 0.038)
        }

        // Velvet Voice natural vocal dynamics
        let vocalGateRamp = max(0.0, min(1.0, (fVocal - 0.060) / 0.085))
        let vocalGateTarget: Float = vocalGateRamp > 0.001 ? powf(fVocal, 0.68) * vocalGateRamp : 0.0
        let vocalCoeff = vocalGateTarget > vocalEnvelope ? (1.0 - expf(-safeDt / 0.008)) : (1.0 - expf(-safeDt / 0.026))
        vocalEnvelope += (vocalGateTarget - vocalEnvelope) * vocalCoeff

        if fSyllable > syllableEnvelope {
            syllableEnvelope = min(1.0, fSyllable)
        } else {
            syllableEnvelope *= expf(-safeDt / 0.028)
        }

        let freshVoicedOnset = frame.isVoiced && !wasVocalVoiced
        wasVocalVoiced = frame.isVoiced
        if freshVoicedOnset {
            vocalOnsetSeq &+= 1
        }
        if fVocal > 0.060 {
            smoothF0 = vibeSanitizeDouble(frame.vocalPitchHz, min: 85, max: 340, fallback: smoothF0)
            smoothF1 = vibeSanitizeDouble(frame.f1Hz, min: 235, max: 920, fallback: smoothF1)
            smoothF2 = vibeSanitizeDouble(frame.f2Hz, min: 620, max: 2320, fallback: smoothF2)
        }

        // 2. Low-end tactile frequencies (60–215 Hz), subtly deepened on Drop-Bloom
        let normalizedBassPitch = max(0.0, min(1.0, (fBassCentHz - 38.0) / 115.0))
        let bloomDeepShift = Double(dropBloomEnvelope) * 5.5
        let bodyHz = max(Self.minTactileHz, 62.0 + normalizedBassPitch * 38.0 - bloomDeepShift)
        let lowResonanceLift = Double(max(0.0, 1.0 - safeIntensity / 0.45)) * 14.0
        let kickHz = max(Self.minTactileHz, 66.0 + 76.0 * exp(-kickPitchPhase / 0.020) + lowResonanceLift - bloomDeepShift * 0.6)

        // 3. Branch: Pitch-Synchronous Velvet Voice Modes (Lyrics & Full Song when singing)
        if preset == .lyrics {
            let vocalRaw = min(1.0, vocalEnvelope * 0.92 + syllableEnvelope * 0.14)
            let consonantRaw = (!frame.isVoiced && fConsonant > 0.18)
                ? min(1.0, powf(fConsonant, 0.72) * 0.65)
                : 0.0

            let velvetSliderGain: Float = safeIntensity <= 0.005 ? 0.0 : (0.22 + 0.78 * powf(safeIntensity, 0.72))
            let vocalLevel = min(preset.maxStrengthCap, vocalRaw * preset.maxStrengthCap * velvetSliderGain * duckGain * velvetGain)
            let consonantLevel = min(0.15, consonantRaw * 0.15 * velvetSliderGain * duckGain * velvetGain)

            let activeNow = (vocalLevel >= 0.025) || (consonantLevel >= 0.022)
            vocalSnapshot = VocalVoiceSnapshot(
                active: activeNow,
                isFullSong: false,
                voiced: frame.isVoiced,
                onsetSeq: vocalOnsetSeq,
                f0: smoothF0,
                f1: smoothF1,
                f2: smoothF2,
                amp1: Double(vibeSanitizeFloat(frame.f1Amp, min: 0.05, max: 1.0, fallback: 0.55)),
                amp2: Double(vibeSanitizeFloat(frame.f2Amp, min: 0.05, max: 1.0, fallback: 0.45)),
                consonantHz: vibeSanitizeDouble(frame.consonantHz, min: 1650, max: 2350, fallback: 2050),
                consonantLevel: consonantLevel,
                vocalLevel: vocalLevel,
                lowAnchorHz: 0,
                lowAnchorStrength: 0,
                updatedAt: now
            )

            _lastOutputLevel = max(vocalLevel, consonantLevel)
            _lastFrequencyHz = activeNow ? (vocalSnapshot.voiced ? smoothF2 : vocalSnapshot.consonantHz) : 0
            os_unfair_lock_unlock(&lock)

            if activeNow {
                ensurePitchSyncVocalLoopRunning()
            }
            return
        }

        if preset == .fullSong {
            let bassPart = max(kickEnvelope * 0.94, subEnvelope * 0.82)
            let rhythmPart = rhythmEnvelope * 0.80 + fRhythm * 0.16
            let vocalPresent = vocalEnvelope > 0.14 && frame.isVoiced

            if vocalPresent {
                let combinedRaw = min(1.0, max(bassPart, vocalEnvelope * 0.82) * 0.80 + min(bassPart, vocalEnvelope) * 0.22)
                let finalLevel = applyPerceptualCurve(
                    rawStrength: combinedRaw,
                    transientEnergy: max(kickEnvelope, syllableEnvelope * 0.75),
                    presetCap: min(0.68, preset.maxStrengthCap),
                    userIntensity: safeIntensity,
                    envelopeGain: duckGain * velvetGain * dropBloomBoost
                )
                let deepAnchorHz = kickEnvelope > 0.14 ? min(132.0, kickHz * 0.90) : bodyHz

                vocalSnapshot = VocalVoiceSnapshot(
                    active: finalLevel >= 0.03,
                    isFullSong: true,
                    voiced: true,
                    onsetSeq: vocalOnsetSeq,
                    f0: smoothF0,
                    f1: smoothF1,
                    f2: smoothF2,
                    amp1: Double(vibeSanitizeFloat(frame.f1Amp, min: 0.05, max: 1.0, fallback: 0.55)),
                    amp2: Double(vibeSanitizeFloat(frame.f2Amp, min: 0.05, max: 1.0, fallback: 0.45)),
                    consonantHz: 2050,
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
                vocalSnapshot.active = false
                let rawStrength = min(1.0, max(bassPart, rhythmPart) * 0.84 + subEnvelope * 0.18)
                let finalLevel = applyPerceptualCurve(
                    rawStrength: rawStrength,
                    transientEnergy: max(kickEnvelope, rhythmEnvelope),
                    presetCap: preset.maxStrengthCap,
                    userIntensity: safeIntensity,
                    envelopeGain: duckGain * velvetGain * dropBloomBoost
                )
                let deepAnchorHz = kickEnvelope > 0.14 ? min(134.0, kickHz * 0.92) : bodyHz
                let snareHz = 174.0 + Double(fRhythm) * 30.0

                if finalLevel < 0.03 || ptr == nil {
                    _lastOutputLevel = 0
                    _lastFrequencyHz = 0
                    os_unfair_lock_unlock(&lock)
                    return
                }
                let useSnare = rhythmEnvelope > 0.16
                let displayHz = useSnare ? ((rhythmEnvelope > kickEnvelope) ? snareHz : deepAnchorHz) : deepAnchorHz
                let h2 = useSnare ? snareHz : min(148.0, bodyHz * 1.5)
                let a1 = useSnare ? 0.54 : 0.74
                let a2 = useSnare ? 0.46 : 0.26
                let durMs = useSnare ? 12.5 : 13.0

                _lastOutputLevel = finalLevel
                _lastFrequencyHz = displayHz
                os_unfair_lock_unlock(&lock)

                actuate2Unsafe(ptr: ptr!, h1: deepAnchorHz, a1: a1, h2: h2, a2: a2, durationMs: durMs, level: finalLevel, allowVocalFormants: false)
                return
            }
        }

        // Non-vocal presets: ensure vocal thread is parked
        vocalSnapshot.active = false

        var h1 = bodyHz, a1 = 1.0
        var h2 = 0.0, a2 = 0.0
        var toneCount = 1
        var rawStrength: Float = 0.0
        var transientEnergy: Float = 0.0
        var displayHz: Double = bodyHz
        var pulseDurationMs: Double = 13.0

        switch preset {
        case .bassOnly:
            let kickWeight = kickEnvelope * 0.94 + powf(fKick, 1.38) * 0.30
            let subWeight  = subEnvelope * 0.86
            rawStrength = min(1.0, max(subWeight, kickWeight) * 0.80 + min(subWeight, kickWeight) * 0.28)
            transientEnergy = kickEnvelope

            let clampedKickHz = min(142.0, max(62.0, kickHz * 0.92))
            toneCount = 2
            if kickEnvelope > 0.12 {
                h1 = clampedKickHz; a1 = Double(0.64 + kickEnvelope * 0.36)
                h2 = bodyHz;        a2 = Double(0.36 + subEnvelope * 0.42)
                displayHz = clampedKickHz
            } else {
                h1 = bodyHz;                     a1 = 0.78
                h2 = min(145.0, bodyHz * 1.5);   a2 = 0.22
                displayHz = bodyHz
            }

        case .cinema:
            let lfeWeight = cinemaLFEEnvelope * 0.94
            let impactWeight = cinemaImpactEnvelope * 1.02
            let combined = max(lfeWeight, impactWeight) * 0.86 + min(lfeWeight, impactWeight) * 0.28
            rawStrength = combined > 0.07 ? min(1.0, powf(combined, 1.08)) : 0.0
            transientEnergy = cinemaImpactEnvelope

            let lfeHz = 60.0 + normalizedBassPitch * 30.0
            let shockHz = min(192.0, 74.0 + 104.0 * exp(-kickPitchPhase / 0.018))
            toneCount = 2
            if cinemaImpactEnvelope > 0.16 && cinemaLFEEnvelope > 0.14 {
                h1 = lfeHz;   a1 = Double(0.56 + cinemaLFEEnvelope * 0.24)
                h2 = shockHz; a2 = Double(0.44 + cinemaImpactEnvelope * 0.30)
                displayHz = (cinemaImpactEnvelope > cinemaLFEEnvelope) ? shockHz : lfeHz
                pulseDurationMs = 14.5
            } else if cinemaImpactEnvelope > 0.14 {
                h1 = shockHz;          a1 = 0.76
                h2 = max(62.0, lfeHz); a2 = 0.24
                displayHz = shockHz
                pulseDurationMs = 11.5
            } else {
                h1 = lfeHz;                    a1 = 0.82
                h2 = min(135.0, lfeHz * 1.5);  a2 = 0.18
                displayHz = lfeHz
                pulseDurationMs = 15.5
            }

        case .rhythmBass:
            let deepWeight   = max(kickEnvelope * 0.96, subEnvelope * 0.84) + fKick * 0.16
            let grooveWeight = rhythmEnvelope * 0.86 + powf(fRhythm, 1.42) * 0.20
            rawStrength = min(1.0, max(deepWeight, grooveWeight) * 0.80 + min(deepWeight, grooveWeight) * 0.28)
            transientEnergy = max(kickEnvelope, rhythmEnvelope * 0.92)

            let snareHz = 176.0 + Double(fRhythm) * 30.0
            let deepAnchorHz = kickEnvelope > 0.14 ? min(134.0, kickHz * 0.92) : bodyHz
            toneCount = 2

            if rhythmEnvelope > 0.16 && (subEnvelope > 0.16 || kickEnvelope > 0.14) {
                h1 = deepAnchorHz; a1 = Double(0.48 + max(kickEnvelope, subEnvelope) * 0.22)
                h2 = snareHz;      a2 = Double(0.44 + rhythmEnvelope * 0.26)
                displayHz = (rhythmEnvelope > kickEnvelope) ? snareHz : deepAnchorHz
                pulseDurationMs = 12.0
            } else if rhythmEnvelope > 0.16 {
                h1 = snareHz;           a1 = 0.70
                h2 = max(66.0, bodyHz); a2 = 0.30
                displayHz = snareHz
                pulseDurationMs = 11.5
            } else if kickEnvelope > 0.12 {
                h1 = deepAnchorHz; a1 = 0.70
                h2 = bodyHz;       a2 = 0.30
                displayHz = deepAnchorHz
            } else {
                h1 = bodyHz;                    a1 = 0.74
                h2 = min(148.0, bodyHz * 1.55); a2 = 0.26
                displayHz = bodyHz
            }

        case .subtle:
            let gentlePulse = max(kickEnvelope * 0.74, subEnvelope * 0.56) + rhythmEnvelope * 0.24
            rawStrength = powf(min(1.0, gentlePulse), 1.15)
            transientEnergy = max(kickEnvelope, rhythmEnvelope * 0.7)
            let calmHz = min(140.0, 74.0 + normalizedBassPitch * 28.0 + Double(kickEnvelope) * 26.0 + lowResonanceLift * 0.6)
            toneCount = 1
            h1 = calmHz; a1 = 1.0
            displayHz = calmHz

        case .lyrics, .fullSong:
            break
        }

        let finalLevel = applyPerceptualCurve(
            rawStrength: rawStrength,
            transientEnergy: transientEnergy,
            presetCap: preset.maxStrengthCap,
            userIntensity: safeIntensity,
            envelopeGain: duckGain * velvetGain * dropBloomBoost
        )

        if finalLevel < 0.03 || ptr == nil {
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = displayHz
        os_unfair_lock_unlock(&lock)

        if toneCount == 1 {
            actuate1Unsafe(ptr: ptr!, h1: h1, durationMs: pulseDurationMs, level: finalLevel, allowVocalFormants: false)
        } else {
            actuate2Unsafe(ptr: ptr!, h1: h1, a1: a1, h2: h2, a2: a2, durationMs: pulseDurationMs, level: finalLevel, allowVocalFormants: false)
        }
    }

    // MARK: - Ringtone Vibration Sync Synthesis

    func processRingtoneTick(frame: TactileFrame, userIntensity: Float, dt: Float = 0.010) {
        let now = CACurrentMediaTime()
        let safeDt = vibeSanitizeFloat(dt, min: 0.001, max: 0.050, fallback: 0.010)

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

        let rEnergy = vibeSanitizeFloat(frame.ringtoneEnergy, min: 0, max: 1)
        let rOnset  = vibeSanitizeFloat(frame.ringtoneOnset, min: 0, max: 1)
        let target = rEnergy > 0.08 ? min(1.0, rEnergy + rOnset * 0.35) : 0.0
        let coeff = target > ringtoneEnvelope ? (1.0 - expf(-safeDt / 0.008)) : (1.0 - expf(-safeDt / 0.032))
        ringtoneEnvelope += (target - ringtoneEnvelope) * coeff

        let effectiveIntensity = max(0.55, vibeSanitizeFloat(userIntensity, min: 0, max: 1))
        let finalLevel = applyPerceptualCurve(
            rawStrength: ringtoneEnvelope,
            transientEnergy: rOnset,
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

        let ringHz = 110.0 + Double(vibeSanitizeFloat(frame.ringtoneCentroidNorm, min: 0, max: 1, fallback: 0.5)) * 96.0
        let subBuzzHz = max(72.0, ringHz * 0.62)

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = ringHz
        os_unfair_lock_unlock(&lock)

        actuate2Unsafe(ptr: ptr!, h1: ringHz, a1: 0.64, h2: subBuzzHz, a2: 0.36, durationMs: 13.0, level: finalLevel, allowVocalFormants: false)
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

    // MARK: - Multi-Finger 4-Texture Silent Draw Mode

    func setDrawIntensity(_ intensity: Float) {
        os_unfair_lock_lock(&lock)
        drawIntensity = vibeSanitizeFloat(intensity, min: 0.0, max: 1.0)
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
            drawIntensity = vibeSanitizeFloat(intensity, min: 0.0, max: 1.0)
            drawTexture = texture
            os_unfair_lock_unlock(&lock)
            return
        }
        drawModeActive = true
        drawIntensity = vibeSanitizeFloat(intensity, min: 0.0, max: 1.0)
        drawTexture = texture
        drawStrokeDistance = 0
        drawClickDistanceAccum = 0
        drawElasticAccum = 0
        pendingStringHz = 0
        pendingStringVel = 0
        pendingStringIndex = -1
        pendingElasticSnap = 0
        drawSmoothSpeed = 0
        drawLastActivityTime = 0
        lastMTFrameTime = 0
        lastPointerDrawLoc = nil
        pointerDrawSpeed = 0
        prevPointerDrawNormX = pointerDrawNormX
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
        pendingStringHz = 0
        pendingStringVel = 0
        pendingStringIndex = -1
        pendingElasticSnap = 0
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
            mtRegisterCallback(dev, VibeEngine.mtFrameCallback)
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
            mtUnregisterCallback?(dev, VibeEngine.mtFrameCallback)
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
        let newNormX = Float(max(0.0, min(1.0, loc.x / screenW)))

        if let prev = lastPointerDrawLoc {
            let dt = max(0.004, min(0.12, now - lastPointerDrawTime))
            let dist = hypot(Double(loc.x - prev.x), Double(loc.y - prev.y))
            let speed = Float(dist / (screenW * 0.35) / dt)
            pointerDrawSpeed = min(4.0, speed)
            if drawTexture == .strings && speed > 0.02 {
                checkStringCrossingsLocked(fromX: prevPointerDrawNormX, toX: newNormX, speed: speed)
            }
            if speed > 0.025 {
                drawLastActivityTime = now
            }
        }
        prevPointerDrawNormX = pointerDrawNormX
        pointerDrawNormX = newNormX
        lastPointerDrawLoc = loc
        lastPointerDrawTime = now
        let needWake = !drawTimerRunning && (pointerDrawSpeed > 0.025 || pendingStringIndex >= 0)
        os_unfair_lock_unlock(&lock)

        if needWake {
            wakeDrawTimer()
        }
    }

    private func checkStringCrossingsLocked(fromX: Float, toX: Float, speed: Float) {
        guard fromX != toX else { return }
        let lo = min(fromX, toX)
        let hi = max(fromX, toX)
        let strings = Self.stringPositions
        for idx in 0..<strings.count {
            let sx = strings[idx]
            if lo < sx && hi >= sx {
                let hz = Self.stringFrequenciesHz[idx]
                if speed >= pendingStringVel || pendingStringIndex < 0 {
                    pendingStringHz = hz
                    pendingStringVel = speed
                    pendingStringIndex = idx
                }
            }
        }
    }

    func evaluateStringCrossingForTesting(fromX: Float, toX: Float) -> [Double] {
        let lo = min(fromX, toX)
        let hi = max(fromX, toX)
        var crossed: [Double] = []
        for idx in 0..<Self.stringPositions.count {
            let sx = Self.stringPositions[idx]
            if lo < sx && hi >= sx {
                crossed.append(Self.stringFrequenciesHz[idx])
            }
        }
        return crossed
    }

    static func elasticParameters(forStretch stretch: Float) -> (hz: Double, interval: Double, rawStrength: Float) {
        let s = vibeSanitizeFloat(stretch, min: 0.0, max: 1.0)
        let hz = 76.0 + Double(s) * 124.0
        let interval = 0.036 - Double(s) * 0.023
        let strength = min(1.0, 0.36 + s * 0.60)
        return (hz, interval, strength)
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

        // Branch B: Multi-Finger 4-Texture Draw Mode Contact Ingestion
        lastMTFrameTime = now
        let currentTexture = drawTexture

        for i in 0..<fingerSlots.count {
            if fingerSlots[i].active && (now - fingerSlots[i].lastSeen) > 0.08 {
                if currentTexture == .elastic && fingerSlots[i].maxStretch > 0.14 {
                    pendingElasticSnap = max(pendingElasticSnap, fingerSlots[i].maxStretch)
                }
                fingerSlots[i].active = false
                fingerSlots[i].speed = 0
                fingerSlots[i].maxStretch = 0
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
                let nx    = vibeSanitizeFloat(rec.load(fromByteOffset: 32, as: Float.self), min: 0, max: 1)
                let ny    = vibeSanitizeFloat(rec.load(fromByteOffset: 36, as: Float.self), min: 0, max: 1)
                let vx    = vibeSanitizeFloat(rec.load(fromByteOffset: 40, as: Float.self), min: -20, max: 20)
                let vy    = vibeSanitizeFloat(rec.load(fromByteOffset: 44, as: Float.self), min: -20, max: 20)
                let size  = vibeSanitizeFloat(rec.load(fromByteOffset: 48, as: Float.self), min: 0, max: 10)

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
                    slot.prevX = slot.x
                    slot.prevY = slot.y
                    if currentTexture == .strings {
                        checkStringCrossingsLocked(fromX: slot.prevX, toX: nx, speed: computedSpeed)
                    } else if currentTexture == .elastic {
                        let stretch = min(1.0, hypotf(nx - slot.anchorX, ny - slot.anchorY) / 0.42)
                        if stretch > slot.maxStretch { slot.maxStretch = stretch }
                    }
                } else {
                    computedSpeed = min(2.0, hypotf(vx, vy) * 0.65)
                    slot.prevX = nx
                    slot.prevY = ny
                    slot.anchorX = nx
                    slot.anchorY = ny
                    slot.maxStretch = 0
                }

                slot.active = true
                slot.identifier = ident
                slot.x = nx
                slot.y = ny
                slot.size = size
                slot.speed = slot.speed * 0.35 + computedSpeed * 0.65
                slot.lastSeen = now
                fingerSlots[slotIdx] = slot

                anyActive = true
                if slot.speed > 0.018 { anyMoving = true }
            }
        }

        for i in 0..<fingerSlots.count {
            if fingerSlots[i].active && fingerSlots[i].lastSeen < now {
                if currentTexture == .elastic && fingerSlots[i].maxStretch > 0.14 {
                    pendingElasticSnap = max(pendingElasticSnap, fingerSlots[i].maxStretch)
                }
                fingerSlots[i].active = false
                fingerSlots[i].speed = 0
                fingerSlots[i].maxStretch = 0
            }
        }

        let hasPendingEvent = (pendingStringIndex >= 0) || (pendingElasticSnap > 0.14)
        if anyMoving || anyActive || hasPendingEvent {
            drawLastActivityTime = now
        }
        let needWake = !drawTimerRunning && (anyMoving || anyActive || hasPendingEvent)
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
        let texture = drawTexture
        let wantSpectrum = drawSpectrumEnabled
        let usingMT = (now - lastMTFrameTime) < 0.35

        let elasticSnap = pendingElasticSnap
        pendingElasticSnap = 0
        let stringPluckIdx = pendingStringIndex
        let stringPluckHz = pendingStringHz
        let stringPluckVel = pendingStringVel
        pendingStringIndex = -1
        pendingStringHz = 0
        pendingStringVel = 0

        var activeCount = 0
        var totalSpeed: Float = 0
        var maxSpeed: Float = 0
        var totalSize: Float = 0
        var maxCurrentStretch: Float = 0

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
                if texture == .elastic {
                    let stretch = min(1.0, hypotf(s.x - s.anchorX, s.y - s.anchorY) / 0.42)
                    if stretch > maxCurrentStretch { maxCurrentStretch = stretch }
                }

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

        if texture == .elastic && elasticSnap > 0.14 && intensity > 0.005 {
            let snapRaw = min(1.0, 0.46 + elasticSnap * 0.54)
            let snapLvl = applyPerceptualCurve(
                rawStrength: snapRaw,
                transientEnergy: 1.0,
                presetCap: 0.86,
                userIntensity: intensity,
                envelopeGain: 1.0
            )
            _lastOutputLevel = snapLvl
            _lastFrequencyHz = 74.0
            let barsCopy = wantSpectrum ? drawVisualBars : Self.zeroDrawSpectrum
            os_unfair_lock_unlock(&lock)

            if snapLvl >= 0.03 {
                DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                    guard let self else { return }
                    self.actuateIfOpen(tones: [(hz: 172.0, amp: 0.78), (hz: 96.0, amp: 0.22)], durationMs: 8.5, level: snapLvl * 0.88)
                    usleep(24_000)
                    self.actuateIfOpen(tones: [(hz: 72.0, amp: 0.76), (hz: 112.0, amp: 0.24)], durationMs: 18.0, level: snapLvl)
                }
            }
            onDrawTelemetry?(DrawTelemetry(
                activeFingers: activeCount,
                outputLevel: min(1.0, snapLvl / 0.86),
                frequencyHz: 74.0,
                spectrum: barsCopy
            ))
            return
        }

        if texture == .strings && stringPluckIdx >= 0 && intensity > 0.005 {
            let stringFrac = Double(stringPluckIdx) / Double(max(1, Self.stringPositions.count - 1))
            let velNorm = min(1.0, powf(max(0.18, stringPluckVel) / 1.75, 0.65))
            let rawPluck = min(1.0, 0.44 + velNorm * 0.54)
            let pluckLvl = applyPerceptualCurve(
                rawStrength: rawPluck,
                transientEnergy: 1.0,
                presetCap: 0.86,
                userIntensity: intensity,
                envelopeGain: 1.0
            )
            let durMs = 17.0 - stringFrac * 6.5
            let h2 = stringPluckHz >= 130.0 ? max(60.0, stringPluckHz * 0.5) : min(212.0, stringPluckHz * 1.5)
            let a1 = stringPluckHz >= 130.0 ? 0.76 : 0.80
            let a2 = stringPluckHz >= 130.0 ? 0.24 : 0.20

            _lastOutputLevel = pluckLvl
            _lastFrequencyHz = stringPluckHz
            let barsCopy = wantSpectrum ? drawVisualBars : Self.zeroDrawSpectrum
            os_unfair_lock_unlock(&lock)

            if let ptr, pluckLvl >= 0.03 {
                actuate2Unsafe(ptr: ptr, h1: stringPluckHz, a1: a1, h2: h2, a2: a2, durationMs: durMs, level: pluckLvl, allowVocalFormants: false)
            }
            onDrawTelemetry?(DrawTelemetry(
                activeFingers: activeCount,
                outputLevel: min(1.0, pluckLvl / 0.86),
                frequencyHz: stringPluckHz,
                spectrum: barsCopy
            ))
            return
        }

        if activeCount == 0 && (now - drawLastActivityTime) > 0.45 {
            drawSmoothSpeed = 0
            drawClickDistanceAccum = 0
            drawElasticAccum = 0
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
            let slowFactor = max(0.0, 1.0 - Double(drawSmoothSpeed / 0.55))
            let spatialGrain = 0.52 + 0.48 * sin(drawStrokeDistance * 165.0)
            let grainEnv = Float(1.0 - slowFactor * (1.0 - spatialGrain) * 0.65)

            let slowGrainHz = 148.0 + Double(min(1.0, drawSmoothSpeed * 2.2)) * 46.0
            let fastGlideHz = 76.0 + Double(speedNorm) * 74.0
            primaryHz = min(Self.maxTactileHz, max(Self.minTactileHz, (slowGrainHz * slowFactor + fastGlideHz * (1.0 - slowFactor)) - Double(pressureWarmth) * 18.0))

            tones = layeredDrawTones(primaryHz: primaryHz, activeCount: activeCount)
            rawStroke = min(1.0, (0.24 + speedNorm * 0.66 + pressureWarmth * 0.14) * grainEnv * fingerFullness)
            transientEnergy = Float(slowFactor) * 0.55 + speedNorm * 0.35
            durationMs = slowFactor > 0.45 ? 13.5 : 18.0

        case .microClicks:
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

        case .strings:
            shouldFire = false
            rawStroke = 0

        case .elastic:
            let params = Self.elasticParameters(forStretch: maxCurrentStretch)
            drawElasticAccum += stepDist
            if drawElasticAccum >= params.interval {
                drawElasticAccum.formTruncatingRemainder(dividingBy: params.interval)
                primaryHz = params.hz
                tones = [
                    (hz: primaryHz, amp: 0.74),
                    (hz: max(62.0, primaryHz * 0.54), amp: 0.26)
                ]
                rawStroke = min(1.0, params.rawStrength * fingerFullness)
                transientEnergy = 0.85
                durationMs = 10.0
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

    // MARK: - Subtle UI Micro-Interaction, Onboarding & Mac Haptics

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

    /// Crafted 3-beat signature tactile welcome demo for the first-time setup "Tap to Feel" preview.
    func playWelcomeFeelSample(intensity: Float) {
        if !isAvailable { _ = openMotor() }
        guard isAvailable else { return }
        let u = vibeSanitizeFloat(intensity, min: 0.35, max: 1.0, fallback: 0.72)
        let scale: Float = 0.46 + 0.54 * powf(u, 0.65)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            self.actuateIfOpen(tones: [(hz: 68, amp: 0.76), (hz: 112, amp: 0.24)], durationMs: 24, level: 0.70 * scale)
            usleep(105_000)
            self.actuateIfOpen(tones: [(hz: 168, amp: 0.68), (hz: 86, amp: 0.32)], durationMs: 13, level: 0.58 * scale)
            usleep(95_000)
            self.actuateIfOpen(tones: [(hz: 76, amp: 0.55), (hz: 136, amp: 0.45)], durationMs: 28, level: 0.76 * scale)
        }
    }

    func playQuickSkipTick() {
        guard isAvailable else { return }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.actuateIfOpen(tones: [(hz: 164, amp: 0.78), (hz: 88, amp: 0.22)], durationMs: 10, level: 0.36)
        }
    }

    func playUpdaterConfirmation(foundUpdate: Bool) {
        guard isAvailable else { return }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if foundUpdate {
                self.actuateIfOpen(tones: [(hz: 136, amp: 0.75), (hz: 78, amp: 0.25)], durationMs: 12, level: 0.42)
                usleep(48_000)
                self.actuateIfOpen(tones: [(hz: 184, amp: 0.78), (hz: 96, amp: 0.22)], durationMs: 14, level: 0.50)
            } else {
                self.actuateIfOpen(tones: [(hz: 154, amp: 0.76), (hz: 84, amp: 0.24)], durationMs: 11, level: 0.36)
            }
        }
    }

    func playMicroConfirmation(preset: FeelPreset, intensity: Float, turningOff: Bool = false) {
        guard isAvailable else { return }

        let u = vibeSanitizeFloat(intensity, min: 0.0, max: 1.0)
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

            case .rhythmBass:
                self.actuateIfOpen(tones: [(hz: 68, amp: 0.70), (hz: 120, amp: 0.30)], durationMs: 22, level: 0.68 * scale)
                usleep(58_000)
                self.actuateIfOpen(tones: [(hz: 76, amp: 0.45), (hz: 186, amp: 0.55)], durationMs: 15, level: 0.54 * scale)

            case .cinema:
                self.actuateIfOpen(tones: [(hz: 64, amp: 0.74), (hz: 138, amp: 0.26)], durationMs: 28, level: 0.72 * scale)
                usleep(48_000)
                self.actuateIfOpen(tones: [(hz: 62, amp: 0.82), (hz: 96, amp: 0.18)], durationMs: 22, level: 0.50 * scale)

            case .lyrics:
                for step in 0..<8 {
                    let frac = Double(step) / 7.0
                    let f1 = 420.0 + frac * 280.0
                    let f2 = 920.0 + frac * 540.0
                    self.actuateIfOpen(
                        tones: [(hz: 165.0, amp: 0.18), (hz: f1, amp: 0.38), (hz: f2, amp: 0.44)],
                        durationMs: 8.2,
                        level: min(0.42, 0.38 * scale),
                        allowVocalFormants: true
                    )
                    usleep(6_200)
                }

            case .fullSong:
                self.actuateIfOpen(
                    tones: [(hz: 72, amp: 0.50), (hz: 520, amp: 0.24), (hz: 1420, amp: 0.26)],
                    durationMs: 20,
                    level: 0.56 * scale,
                    allowVocalFormants: true
                )

            case .subtle:
                self.actuateIfOpen(tones: [(hz: 96, amp: 1.0)], durationMs: 16, level: 0.34 * scale)
            }
        }
    }

    func playFourFingerConfirmation(turningOn: Bool, intensity: Float) {
        guard isAvailable else { return }
        let scale = max(0.32, min(0.70, 0.32 + 0.42 * powf(vibeSanitizeFloat(intensity, min: 0, max: 1), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let hz: Double = turningOn ? 128.0 : 82.0
            self?.actuateIfOpen(tones: [(hz: hz, amp: 1.0)], durationMs: 15, level: 0.42 * scale)
        }
    }

    func playDrawConfirmation(enabled: Bool, intensity: Float, texture: DrawTexture) {
        guard isAvailable else { return }

        let scale = max(0.30, min(0.75, 0.32 + 0.46 * powf(vibeSanitizeFloat(intensity, min: 0, max: 1), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if !enabled {
                self.actuateIfOpen(tones: [(hz: 86, amp: 1.0)], durationMs: 14, level: 0.30 * scale)
                return
            }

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

            case .strings:
                let strumHz: [Double] = [72.0, 116.0, 174.0]
                for (i, hz) in strumHz.enumerated() {
                    self.actuateIfOpen(tones: [(hz: hz, amp: 0.78), (hz: max(60.0, hz * 0.5), amp: 0.22)], durationMs: 15.0 - Double(i) * 2.0, level: 0.54 * scale)
                    usleep(42_000)
                }

            case .elastic:
                self.actuateIfOpen(tones: [(hz: 112, amp: 0.78), (hz: 66, amp: 0.22)], durationMs: 10, level: 0.42 * scale)
                usleep(34_000)
                self.actuateIfOpen(tones: [(hz: 178, amp: 0.78), (hz: 94, amp: 0.22)], durationMs: 9, level: 0.54 * scale)
                usleep(28_000)
                self.actuateIfOpen(tones: [(hz: 72, amp: 0.78), (hz: 110, amp: 0.22)], durationMs: 18, level: 0.62 * scale)
            }
        }
    }

    func playAppFocusConfirmation(enabled: Bool, intensity: Float) {
        guard isAvailable else { return }
        let scale = max(0.30, min(0.68, 0.32 + 0.42 * powf(vibeSanitizeFloat(intensity, min: 0, max: 1), 0.65)))
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            if enabled {
                self.actuateIfOpen(tones: [(hz: 164, amp: 0.78), (hz: 92, amp: 0.22)], durationMs: 11, level: 0.44 * scale)
            } else {
                self.actuateIfOpen(tones: [(hz: 96, amp: 1.0)], durationMs: 12, level: 0.32 * scale)
            }
        }
    }

    /// Plays a crisp silent macOS Force Touch detent driven by Mac Haptics' OWN independent intensity slider
    /// (`macHapticsIntensity: 0.0...1.0`), and reports live pulse telemetry to the dedicated Mac Haptics meter.
    func playMacHaptic(_ kind: MacHapticKind, intensity macHapticsIntensity: Float) {
        let u = vibeSanitizeFloat(macHapticsIntensity, min: 0.0, max: 1.0)
        guard u > 0.005 else { return }

        if !isAvailable { _ = openMotor() }
        guard isAvailable else { return }

        // Independent smooth perceptual scale across the full 1–100% dedicated Mac Haptics slider
        let scale: Float = max(0.18, min(1.0, 0.22 + 0.78 * powf(u, 0.62)))
        let pulseCallback = onMacHapticPulse

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            var reportedHz: Double = 148.0
            var reportedLevel: Float = 0.0

            switch kind {
            case .spaceSwipe:
                reportedHz = 124.0
                reportedLevel = min(0.86, 0.80 * scale)
                self.actuateIfOpen(
                    tones: [(hz: 84.0, amp: 0.62), (hz: 164.0, amp: 0.38)],
                    durationMs: 18.0,
                    level: reportedLevel
                )

            case .volumeStep(let up, let lvl):
                let clamped = Double(vibeSanitizeFloat(lvl, min: 0.0, max: 1.0))
                let hz = 124.0 + clamped * 72.0 + (up ? 8.0 : -6.0)
                reportedHz = hz
                reportedLevel = min(0.84, 0.74 * scale)
                self.actuateIfOpen(
                    tones: [(hz: hz, amp: 0.76), (hz: max(66.0, hz * 0.52), amp: 0.24)],
                    durationMs: 13.5,
                    level: reportedLevel
                )
                if clamped <= 0.01 || clamped >= 0.99 {
                    usleep(28_000)
                    self.actuateIfOpen(
                        tones: [(hz: 74.0, amp: 0.80), (hz: 120.0, amp: 0.20)],
                        durationMs: 16.0,
                        level: min(0.86, reportedLevel * 1.06)
                    )
                }

            case .brightnessStep(let up, let lvl):
                let clamped = Double(vibeSanitizeFloat(lvl, min: 0.0, max: 1.0))
                let hz = 130.0 + clamped * 68.0 + (up ? 6.0 : -6.0)
                reportedHz = hz
                reportedLevel = min(0.82, 0.70 * scale)
                self.actuateIfOpen(
                    tones: [(hz: hz, amp: 0.78), (hz: max(68.0, hz * 0.52), amp: 0.22)],
                    durationMs: 13.0,
                    level: reportedLevel
                )
                if clamped <= 0.01 || clamped >= 0.99 {
                    usleep(28_000)
                    self.actuateIfOpen(
                        tones: [(hz: 76.0, amp: 0.80), (hz: 122.0, amp: 0.20)],
                        durationMs: 15.0,
                        level: min(0.84, reportedLevel * 1.06)
                    )
                }

            case .muteToggle(let muted):
                if muted {
                    reportedHz = 72.0
                    reportedLevel = min(0.86, 0.78 * scale)
                    self.actuateIfOpen(
                        tones: [(hz: 72.0, amp: 0.78), (hz: 118.0, amp: 0.22)],
                        durationMs: 20.0,
                        level: reportedLevel
                    )
                } else {
                    reportedHz = 186.0
                    reportedLevel = min(0.84, 0.74 * scale)
                    self.actuateIfOpen(
                        tones: [(hz: 146.0, amp: 0.78), (hz: 84.0, amp: 0.22)],
                        durationMs: 12.0,
                        level: min(0.82, 0.68 * scale)
                    )
                    usleep(30_000)
                    self.actuateIfOpen(
                        tones: [(hz: 186.0, amp: 0.80), (hz: 96.0, amp: 0.20)],
                        durationMs: 12.0,
                        level: reportedLevel
                    )
                }

            case .appSwitch:
                reportedHz = 162.0
                reportedLevel = min(0.76, 0.62 * scale)
                self.actuateIfOpen(
                    tones: [(hz: 162.0, amp: 0.74), (hz: 86.0, amp: 0.26)],
                    durationMs: 12.0,
                    level: reportedLevel
                )

            case .sliderPreview:
                reportedHz = 152.0
                reportedLevel = min(0.84, 0.74 * scale)
                self.actuateIfOpen(
                    tones: [(hz: 152.0, amp: 0.76), (hz: 84.0, amp: 0.24)],
                    durationMs: 13.0,
                    level: reportedLevel
                )
            }

            let meterNorm = min(1.0, reportedLevel / 0.86)
            pulseCallback?(meterNorm, reportedHz, kind.shortBadge)
        }
    }

    // MARK: - Low-Level Direct-CF Safe Actuation (Zero Swift Dictionary Bridging Overhead)

    @inline(__always)
    private func makeToneCFDict(hz: Double, amp: Double, durationNum: CFNumber) -> CFMutableDictionary {
        var keyCB = kCFTypeDictionaryKeyCallBacks
        var valCB = kCFTypeDictionaryValueCallBacks
        let dict = CFDictionaryCreateMutable(kCFAllocatorDefault, 5, &keyCB, &valCB)!
        var ampVal = amp
        var kHzVal = hz / 1000.0
        let ampNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &ampVal)!
        let kHzNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &kHzVal)!

        CFDictionarySetValue(dict, ActuationCFKeys.type, ActuationCFKeys.sine)
        withExtendedLifetime(ampNum) {
            CFDictionarySetValue(dict, ActuationCFKeys.amplitude, Unmanaged.passUnretained(ampNum).toOpaque())
        }
        withExtendedLifetime(durationNum) {
            CFDictionarySetValue(dict, ActuationCFKeys.durationMS, Unmanaged.passUnretained(durationNum).toOpaque())
        }
        CFDictionarySetValue(dict, ActuationCFKeys.delayMS, ActuationCFKeys.zeroNum)
        withExtendedLifetime(kHzNum) {
            CFDictionarySetValue(dict, ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(kHzNum).toOpaque())
        }
        return dict
    }

    @inline(__always)
    private func fireCFActuation(
        ptr: UnsafeMutableRawPointer,
        tonesArray: CFArray,
        durationNum: CFNumber,
        safeLevel: Float
    ) {
        guard let mtActuationCreate, let mtActuationPlay else { return }

        var keyCB = kCFTypeDictionaryKeyCallBacks
        var valCB = kCFTypeDictionaryValueCallBacks
        let baseDict = CFDictionaryCreateMutable(kCFAllocatorDefault, 3, &keyCB, &valCB)!
        CFDictionarySetValue(baseDict, ActuationCFKeys.type, ActuationCFKeys.gaussian)
        CFDictionarySetValue(baseDict, ActuationCFKeys.amplitude, ActuationCFKeys.zeroNum)
        withExtendedLifetime(durationNum) {
            CFDictionarySetValue(baseDict, ActuationCFKeys.durationMS, Unmanaged.passUnretained(durationNum).toOpaque())
        }

        let shapeDict = CFDictionaryCreateMutable(kCFAllocatorDefault, 2, &keyCB, &valCB)!
        withExtendedLifetime(baseDict) {
            CFDictionarySetValue(shapeDict, ActuationCFKeys.baseWaveform, Unmanaged.passUnretained(baseDict).toOpaque())
        }
        withExtendedLifetime(tonesArray) {
            CFDictionarySetValue(shapeDict, ActuationCFKeys.tones, Unmanaged.passUnretained(tonesArray).toOpaque())
        }

        guard let actuation = mtActuationCreate(shapeDict, 0) else { return }
        _ = mtActuationPlay(actuation, ptr, 0, safeLevel, 0)
        Unmanaged<AnyObject>.fromOpaque(actuation).release()
    }

    private func actuate1Unsafe(
        ptr: UnsafeMutableRawPointer,
        h1: Double,
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        let safeLevel = vibeSanitizeFloat(level, min: 0.0, max: Self.hardMaxLevel)
        guard safeLevel > 0.0001 else { return }
        var safeMs = vibeSanitizeDouble(durationMs, min: Self.minPulseMs, max: Self.maxPulseMs, fallback: 10.0)
        let maxHz = allowVocalFormants ? Self.maxVocalHz : Self.maxTactileHz
        let safeH1 = vibeSanitizeDouble(h1, min: Self.minTactileHz, max: maxHz, fallback: 80.0)

        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &safeMs)!
        let t1 = makeToneCFDict(hz: safeH1, amp: 1.0, durationNum: durNum)

        var arrCB = kCFTypeArrayCallBacks
        let arr = CFArrayCreateMutable(kCFAllocatorDefault, 1, &arrCB)!
        withExtendedLifetime(t1) {
            CFArrayAppendValue(arr, Unmanaged.passUnretained(t1).toOpaque())
        }
        fireCFActuation(ptr: ptr, tonesArray: arr, durationNum: durNum, safeLevel: safeLevel)
    }

    private func actuate2Unsafe(
        ptr: UnsafeMutableRawPointer,
        h1: Double, a1: Double,
        h2: Double, a2: Double,
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        let safeLevel = vibeSanitizeFloat(level, min: 0.0, max: Self.hardMaxLevel)
        guard safeLevel > 0.0001 else { return }
        var safeMs = vibeSanitizeDouble(durationMs, min: Self.minPulseMs, max: Self.maxPulseMs, fallback: 10.0)
        let maxHz = allowVocalFormants ? Self.maxVocalHz : Self.maxTactileHz
        let sH1 = vibeSanitizeDouble(h1, min: Self.minTactileHz, max: maxHz, fallback: 80.0)
        let sH2 = vibeSanitizeDouble(h2, min: Self.minTactileHz, max: maxHz, fallback: 120.0)
        let sA1 = vibeSanitizeDouble(a1, min: 0.0, max: 100.0, fallback: 0.0)
        let sA2 = vibeSanitizeDouble(a2, min: 0.0, max: 100.0, fallback: 0.0)
        let sum = sA1 + sA2
        guard sum > 1e-6 else { return }
        let inv = 1.0 / sum

        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &safeMs)!
        let t1 = makeToneCFDict(hz: sH1, amp: sA1 * inv, durationNum: durNum)
        let t2 = makeToneCFDict(hz: sH2, amp: sA2 * inv, durationNum: durNum)

        var arrCB = kCFTypeArrayCallBacks
        let arr = CFArrayCreateMutable(kCFAllocatorDefault, 2, &arrCB)!
        withExtendedLifetime(t1) {
            CFArrayAppendValue(arr, Unmanaged.passUnretained(t1).toOpaque())
        }
        withExtendedLifetime(t2) {
            CFArrayAppendValue(arr, Unmanaged.passUnretained(t2).toOpaque())
        }
        fireCFActuation(ptr: ptr, tonesArray: arr, durationNum: durNum, safeLevel: safeLevel)
    }

    private func actuate3Unsafe(
        ptr: UnsafeMutableRawPointer,
        h1: Double, a1: Double,
        h2: Double, a2: Double,
        h3: Double, a3: Double,
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        let safeLevel = vibeSanitizeFloat(level, min: 0.0, max: Self.hardMaxLevel)
        guard safeLevel > 0.0001 else { return }
        var safeMs = vibeSanitizeDouble(durationMs, min: Self.minPulseMs, max: Self.maxPulseMs, fallback: 10.0)
        let maxHz = allowVocalFormants ? Self.maxVocalHz : Self.maxTactileHz
        let sH1 = vibeSanitizeDouble(h1, min: Self.minTactileHz, max: maxHz, fallback: 165.0)
        let sH2 = vibeSanitizeDouble(h2, min: Self.minTactileHz, max: maxHz, fallback: 500.0)
        let sH3 = vibeSanitizeDouble(h3, min: Self.minTactileHz, max: maxHz, fallback: 1480.0)
        let sA1 = vibeSanitizeDouble(a1, min: 0.0, max: 100.0, fallback: 0.0)
        let sA2 = vibeSanitizeDouble(a2, min: 0.0, max: 100.0, fallback: 0.0)
        let sA3 = vibeSanitizeDouble(a3, min: 0.0, max: 100.0, fallback: 0.0)
        let sum = sA1 + sA2 + sA3
        guard sum > 1e-6 else { return }
        let inv = 1.0 / sum

        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &safeMs)!
        let t1 = makeToneCFDict(hz: sH1, amp: sA1 * inv, durationNum: durNum)
        let t2 = makeToneCFDict(hz: sH2, amp: sA2 * inv, durationNum: durNum)
        let t3 = makeToneCFDict(hz: sH3, amp: sA3 * inv, durationNum: durNum)

        var arrCB = kCFTypeArrayCallBacks
        let arr = CFArrayCreateMutable(kCFAllocatorDefault, 3, &arrCB)!
        withExtendedLifetime(t1) {
            CFArrayAppendValue(arr, Unmanaged.passUnretained(t1).toOpaque())
        }
        withExtendedLifetime(t2) {
            CFArrayAppendValue(arr, Unmanaged.passUnretained(t2).toOpaque())
        }
        withExtendedLifetime(t3) {
            CFArrayAppendValue(arr, Unmanaged.passUnretained(t3).toOpaque())
        }
        fireCFActuation(ptr: ptr, tonesArray: arr, durationNum: durNum, safeLevel: safeLevel)
    }

    private func actuateUnsafe(
        ptr: UnsafeMutableRawPointer,
        tones: [(hz: Double, amp: Double)],
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        guard let clean = Self.sanitizeActuation(
            tones: tones,
            durationMs: durationMs,
            level: level,
            allowVocalFormants: allowVocalFormants
        ) else { return }

        var safeMs = clean.durationMs
        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &safeMs)!

        var arrCB = kCFTypeArrayCallBacks
        let arr = CFArrayCreateMutable(kCFAllocatorDefault, clean.tones.count, &arrCB)!
        for t in clean.tones {
            let dict = makeToneCFDict(hz: t.hz, amp: t.amp, durationNum: durNum)
            withExtendedLifetime(dict) {
                CFArrayAppendValue(arr, Unmanaged.passUnretained(dict).toOpaque())
            }
        }
        fireCFActuation(ptr: ptr, tonesArray: arr, durationNum: durNum, safeLevel: clean.level)
    }
}
