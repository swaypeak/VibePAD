// VibeEngine.swift
// VibePAD V5 — Force Touch Tactile Synthesis Engine (Reusable CF Templates, Zero usleep, Studio Physics)
//
// Preserves 100% of V4 Build 15's MultitouchSupport SPI & safety invariants while adding all V5 upgrades:
// - VE-1: Pointer-press timestamp + NSEvent.pressedMouseButtons reconciliation (never stuck DUCKED)
// - VE-2: mtActuationPlay return-code recovery + wake deviceList/callback re-anchor + #123 Active Trackpad
// - VE-3: drawQueue-owned drawTimer + monotonic drawSessionGen (zero orphaned Elastic snaps)
// - VE-4: Gated tapInvalidated + multi-finger (>= 2) tap window start for staggered 4-Finger Taps
// - VE-5 & #118: Zero usleep anywhere! Serialized macHapticQueue + mach_wait_until + #97 0% CPU vocal park
// - VE-6: Full Song chorus rhythm snap fused into Velvet Voice blend
// - Section 3.0.B #1: Pre-allocated reusable 1/2/3-tone CFMutableDictionary templates + sustain elision
// - Studio Physics: #1 Soft-Knee Limiter (0.78->0.90), #71 Taptic Resonance EQ (60–215 Hz),
//   #30 Beater+Boom Kick, #13 Sidechain Ducking, #14 Aftershock, #78 Sub Tightness, #34 IMAX Explosion,
//   #15 Hi-Hat Shimmer, #16 Stereo Width, #17 Ballad Warmth, #18 Double-Time AutoFeel, #29 Tape-Stop Dive,
//   #32 Swing Pocket, #33 Vibrato, #35 Desk-Tap Tone, #44 Thermal Guard, #55 Climax Lift, #65–#70 Genre Pack,
//   #73 ~60 ms Zero-Click Auto-Duck, #75 Downbeat Lock, #85 Eyes-Free 4-Finger Signatures, #120–#122,
//   all 18 MacHapticKind waveforms, and StudioPresetConfig custom rig execution.

import AppKit
import CoreFoundation
import Foundation
import QuartzCore

// MARK: - Zero-Allocation Fixed-Capacity Touch & Vocal Structs

struct FingerSlot {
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

struct TapAnchorSlot {
    var used: Bool = false
    var identifier: Int32 = 0
    var startX: Float = 0
    var startY: Float = 0
}

/// Snapshot consumed by the zero-spin pitch-synchronous Velvet Voice vocal thread (#97).
struct VocalVoiceSnapshot {
    var active: Bool = false
    var isFullSong: Bool = false
    var voiced: Bool = false
    var onsetSeq: UInt64 = 0
    var f0: Double = 165.0
    var f1: Double = 500.0
    var f2: Double = 1480.0
    var amp1: Double = 0.55
    var amp2: Double = 0.45
    var vibratoWave: Float = 0.0
    var consonantHz: Double = 2050.0
    var consonantLevel: Float = 0.0
    var vocalLevel: Float = 0.0
    var lowAnchorHz: Double = 78.0
    var lowAnchorStrength: Float = 0.0
    var snareSnapHz: Double = 186.0
    var snareSnapStrength: Float = 0.0
    var updatedAt: CFTimeInterval = 0.0
}

// MARK: - Pre-Interned CoreFoundation Actuation Keys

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

// MARK: - Pre-Allocated Reusable 1/2/3-Tone CF Template Pool (Section 3.0.B #1 — Zero Dict/Array Allocs)

private final class ReusableCFTemplateSet: @unchecked Sendable {
    private struct Template {
        let shapeDict: CFMutableDictionary
        let baseDict: CFMutableDictionary
        let toneDicts: [CFMutableDictionary]
    }

    private let t1: Template
    private let t2: Template
    private let t3: Template

    init() {
        self.t1 = Self.makeTemplate(toneCount: 1)
        self.t2 = Self.makeTemplate(toneCount: 2)
        self.t3 = Self.makeTemplate(toneCount: 3)
    }

    private static func makeTemplate(toneCount: Int) -> Template {
        var keyCB = kCFTypeDictionaryKeyCallBacks
        var valCB = kCFTypeDictionaryValueCallBacks
        var arrCB = kCFTypeArrayCallBacks

        let baseDict = CFDictionaryCreateMutable(kCFAllocatorDefault, 3, &keyCB, &valCB)!
        CFDictionarySetValue(baseDict, ActuationCFKeys.type, ActuationCFKeys.gaussian)
        CFDictionarySetValue(baseDict, ActuationCFKeys.amplitude, ActuationCFKeys.zeroNum)
        CFDictionarySetValue(baseDict, ActuationCFKeys.durationMS, ActuationCFKeys.zeroNum)

        let arr = CFArrayCreateMutable(kCFAllocatorDefault, toneCount, &arrCB)!
        var dicts: [CFMutableDictionary] = []
        dicts.reserveCapacity(toneCount)
        for _ in 0..<toneCount {
            let td = CFDictionaryCreateMutable(kCFAllocatorDefault, 5, &keyCB, &valCB)!
            CFDictionarySetValue(td, ActuationCFKeys.type, ActuationCFKeys.sine)
            CFDictionarySetValue(td, ActuationCFKeys.delayMS, ActuationCFKeys.zeroNum)
            CFDictionarySetValue(td, ActuationCFKeys.amplitude, ActuationCFKeys.zeroNum)
            CFDictionarySetValue(td, ActuationCFKeys.durationMS, ActuationCFKeys.zeroNum)
            CFDictionarySetValue(td, ActuationCFKeys.frequencykHz, ActuationCFKeys.zeroNum)
            CFArrayAppendValue(arr, Unmanaged.passUnretained(td).toOpaque())
            dicts.append(td)
        }

        let shapeDict = CFDictionaryCreateMutable(kCFAllocatorDefault, 2, &keyCB, &valCB)!
        CFDictionarySetValue(shapeDict, ActuationCFKeys.baseWaveform, Unmanaged.passUnretained(baseDict).toOpaque())
        CFDictionarySetValue(shapeDict, ActuationCFKeys.tones, Unmanaged.passUnretained(arr).toOpaque())

        return Template(shapeDict: shapeDict, baseDict: baseDict, toneDicts: dicts)
    }

    @inline(__always)
    func prepare1(h1: Double, durationMs: Double) -> CFDictionary {
        var ms = durationMs
        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &ms)!
        var amp1: Double = 1.0
        var khz1 = h1 / 1000.0
        let a1Num = CFNumberCreate(kCFAllocatorDefault, .float64Type, &amp1)!
        let f1Num = CFNumberCreate(kCFAllocatorDefault, .float64Type, &khz1)!

        withExtendedLifetime((durNum, a1Num, f1Num)) {
            let dPtr = Unmanaged.passUnretained(durNum).toOpaque()
            CFDictionarySetValue(t1.baseDict, ActuationCFKeys.durationMS, dPtr)
            let td = t1.toneDicts[0]
            CFDictionarySetValue(td, ActuationCFKeys.amplitude, Unmanaged.passUnretained(a1Num).toOpaque())
            CFDictionarySetValue(td, ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(td, ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(f1Num).toOpaque())
        }
        return t1.shapeDict
    }

    @inline(__always)
    func prepare2(h1: Double, a1: Double, h2: Double, a2: Double, durationMs: Double) -> CFDictionary {
        var ms = durationMs
        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &ms)!
        var va1 = a1, vf1 = h1 / 1000.0
        var va2 = a2, vf2 = h2 / 1000.0
        let nA1 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &va1)!
        let nF1 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &vf1)!
        let nA2 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &va2)!
        let nF2 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &vf2)!

        withExtendedLifetime((durNum, nA1, nF1, nA2, nF2)) {
            let dPtr = Unmanaged.passUnretained(durNum).toOpaque()
            CFDictionarySetValue(t2.baseDict, ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t2.toneDicts[0], ActuationCFKeys.amplitude, Unmanaged.passUnretained(nA1).toOpaque())
            CFDictionarySetValue(t2.toneDicts[0], ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t2.toneDicts[0], ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(nF1).toOpaque())
            CFDictionarySetValue(t2.toneDicts[1], ActuationCFKeys.amplitude, Unmanaged.passUnretained(nA2).toOpaque())
            CFDictionarySetValue(t2.toneDicts[1], ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t2.toneDicts[1], ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(nF2).toOpaque())
        }
        return t2.shapeDict
    }

    @inline(__always)
    func prepare3(h1: Double, a1: Double, h2: Double, a2: Double, h3: Double, a3: Double, durationMs: Double) -> CFDictionary {
        var ms = durationMs
        let durNum = CFNumberCreate(kCFAllocatorDefault, .float64Type, &ms)!
        var va1 = a1, vf1 = h1 / 1000.0
        var va2 = a2, vf2 = h2 / 1000.0
        var va3 = a3, vf3 = h3 / 1000.0
        let nA1 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &va1)!
        let nF1 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &vf1)!
        let nA2 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &va2)!
        let nF2 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &vf2)!
        let nA3 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &va3)!
        let nF3 = CFNumberCreate(kCFAllocatorDefault, .float64Type, &vf3)!

        withExtendedLifetime((durNum, nA1, nF1, nA2, nF2, nA3, nF3)) {
            let dPtr = Unmanaged.passUnretained(durNum).toOpaque()
            CFDictionarySetValue(t3.baseDict, ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t3.toneDicts[0], ActuationCFKeys.amplitude, Unmanaged.passUnretained(nA1).toOpaque())
            CFDictionarySetValue(t3.toneDicts[0], ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t3.toneDicts[0], ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(nF1).toOpaque())
            CFDictionarySetValue(t3.toneDicts[1], ActuationCFKeys.amplitude, Unmanaged.passUnretained(nA2).toOpaque())
            CFDictionarySetValue(t3.toneDicts[1], ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t3.toneDicts[1], ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(nF2).toOpaque())
            CFDictionarySetValue(t3.toneDicts[2], ActuationCFKeys.amplitude, Unmanaged.passUnretained(nA3).toOpaque())
            CFDictionarySetValue(t3.toneDicts[2], ActuationCFKeys.durationMS, dPtr)
            CFDictionarySetValue(t3.toneDicts[2], ActuationCFKeys.frequencykHz, Unmanaged.passUnretained(nF3).toOpaque())
        }
        return t3.shapeDict
    }
}

// MARK: - Thread-Safe Registry for C MultitouchSupport Callback

final class TouchCallbackRegistry: @unchecked Sendable {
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

    // Private MultitouchSupport C function signatures
    typealias CreateList       = @convention(c) () -> Unmanaged<CFArray>?
    typealias GetID            = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    typealias IsBuiltIn        = @convention(c) (UnsafeMutableRawPointer) -> Bool
    typealias ActuatorCreate   = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    typealias ActuatorOpen     = @convention(c) (CFTypeRef) -> Int32
    typealias ActuatorClose    = @convention(c) (CFTypeRef) -> Int32
    typealias ActuationCreate  = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    typealias ActuationPlay    = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32
    typealias FrameCallback    = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    typealias RegisterCallback = @convention(c) (UnsafeMutableRawPointer, FrameCallback) -> Void
    typealias DeviceStart      = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    typealias DeviceStop       = @convention(c) (UnsafeMutableRawPointer) -> Void

    private let frameworkHandle: UnsafeMutableRawPointer?
    let mtCreateList: CreateList?
    let mtGetID: GetID?
    let mtIsBuiltIn: IsBuiltIn?
    private let mtActuatorCreate: ActuatorCreate?
    private let mtActuatorOpen: ActuatorOpen?
    private let mtActuatorClose: ActuatorClose?
    private let mtActuationCreate: ActuationCreate?
    private let mtActuationPlay: ActuationPlay?
    let mtRegisterCallback: RegisterCallback?
    let mtUnregisterCallback: RegisterCallback?
    let mtDeviceStart: DeviceStart?
    let mtDeviceStop: DeviceStop?

    // Hard hardware safety invariants (non-negotiable)
    static let hardMaxLevel: Float = kVibeHardMaxLevel
    static let minTactileHz: Double = kVibeMinTactileHz
    static let maxTactileHz: Double = kVibeMaxTactileHz
    static let maxVocalHz: Double = kVibeMaxVocalHz
    static let minPulseMs: Double = kVibeMinPulseMs
    static let maxPulseMs: Double = kVibeMaxPulseMs

    // High-resolution Mach clock conversion
    private let ticksPerSecond: Double

    // Pre-allocated reusable CF templates (Section 3.0.B #1 — dedicated sets prevent lock contention)
    private let mainCFTemplates = ReusableCFTemplateSet()
    private let vocalCFTemplates = ReusableCFTemplateSet()
    private var mainCFLock = os_unfair_lock()
    private var musicTickLock = os_unfair_lock()

    var lock = os_unfair_lock()
    private var motor: CFTypeRef?
    var motorPointer: UnsafeMutableRawPointer?
    var motorDeviceID: UInt64 = 0
    var deviceList: CFArray?
    private var consecutivePlayErrors: Int = 0
    private var lastReopenAttemptTime: CFTimeInterval = 0
    private(set) var isBuiltInTrackpad: Bool = false
    private(set) var statusMessage: String?

    /// Optional VibeLink reference for #107 self-echo blanking & #105 interactive key flash.
    weak var vibeLink: VibeLinkCoordinator?

    /// Optional dry-run / test sink: when set, fires sanitized actuations to this hook instead of hardware.
    var onMockActuation: (@Sendable (SanitizedActuation) -> Void)?
    var mockHardwareMode: Bool = false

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

    // V5 Deterministic 100 Hz Multi-Stage State Machines (Zero usleep, Section 3.0 #1)
    private var kickStageFrame: Int = 99       // #30 Beater+Boom & #13 Sidechain & #14 Aftershock
    private var kickStagePeak: Float = 0
    private var cinemaStageFrame: Int = 99     // #34 IMAX Two-Stage Supersonic Crack -> Rolling Rumble
    private var cinemaStagePeak: Float = 0
    private var lastClapRippleTime: CFTimeInterval = 0
    private var lastHiHatTickTime: CFTimeInterval = 0
    private var lastCountdownTickTime: CFTimeInterval = 0
    private var lastPrimaryTransientTime: CFTimeInterval = -10.0
    private var smooth808Hz: Double = 78.0
    private var wasVocalVoiced: Bool = false
    private var vocalOnsetSeq: UInt64 = 0
    private var smoothF0: Double = 165.0
    private var smoothF1: Double = 500.0
    private var smoothF2: Double = 1480.0
    private var envelopesSettledSilent: Bool = true
    private var thermalCritical: Bool = false  // #44 Palm-Cool Thermal Guard

    // Section 3.0.B #1 Sustain Elision state
    private var lastSustainFireTime: CFTimeInterval = -10.0
    private var lastSustainHz: Double = 0
    private var lastSustainLevel: Float = 0

    // Dedicated demand-driven pitch-synchronous vocal thread (#97 0% CPU semaphore parking)
    private var vocalSnapshot = VocalVoiceSnapshot()
    private var vocalThreadStopRequested: Bool = false
    private var vocalThreadRunning: Bool = false
    private var vocalThread: Thread?
    private let vocalWakeSemaphore = DispatchSemaphore(value: 0)

    // Click/drag ducking (#73 ~60 ms Zero-Click Re-Entry, VE-1 stuck-press recovery) & Velvet Fade-In
    var duckGain: Float = 1.0
    var duckUntilTime: CFTimeInterval = 0
    var pointerPressed: Bool = false
    var pointerPressedAt: CFTimeInterval = 0
    private var velvetFadeInEnabled: Bool = true
    private var fadeInProgress: Float = 1.0
    private var silenceStartTime: CFTimeInterval = 0
    private var wasFrameSilent: Bool = true

    // Live telemetry
    var _lastFrequencyHz: Double = 0
    var _lastOutputLevel: Float = 0
    var _isDucked: Bool = false
    var _lastDropBloom: Float = 0
    var isMusicActivelyPlaying: Bool = false // suppresses #115 Scroller during music beats

    // Mouse / Force Touch click-and-drag monitors
    private var globalMonitor: Any?
    private var localMonitor: Any?

    // Shared MultitouchSupport Stream State (Draw 2.0 + 4-Finger Tap + #115 Scroller)
    var mtCallbacksRegistered: Bool = false
    var mtRegisteredDevices: [UnsafeMutableRawPointer] = []

    // Draw Mode 2.0 state (5 textures: Regular, Micro-Clicks, Elastic, Drum Pads, Ripple)
    var drawModeActive: Bool = false
    var drawSpectrumEnabled: Bool = false
    var drawIntensity: Float = 0.72
    var drawTexture: DrawTexture = .regular
    var drawSessionGen: UInt64 = 0 // VE-3 monotonic session token
    var fingerSlots: [FingerSlot] = Array(repeating: FingerSlot(), count: 10)
    var lastMTFrameTime: CFTimeInterval = 0
    var lastPointerDrawLoc: NSPoint?
    var lastPointerDrawTime: CFTimeInterval = 0
    var pointerDrawSpeed: Float = 0
    var pointerDrawNormX: Float = 0.5
    var pointerDrawNormY: Float = 0.5
    var drawStrokeDistance: Double = 0
    var drawClickDistanceAccum: Double = 0
    var drawElasticAccum: Double = 0
    var pendingElasticSnap: Float = 0
    var activePadIndex: Int = -1
    var activePadDecayUntil: CFTimeInterval = 0
    var padVoiceGens: [UInt64] = [0, 0, 0, 0] // Isolated per-pad voice tokens (0=808 Kick, 1=Snare, 2=Tom, 3=Hat)
    var rippleEnergy: Float = 0
    var ripplePhase: Float = 0
    var lastRipplePulseTime: CFTimeInterval = 0
    var rippleOriginTime: CFTimeInterval = 0
    var rippleOriginHz: Double = 112.0
    var rippleBaseStrength: Float = 0
    var rippleNextRingIndex: Int = 99
    var drawRippleDragAccum: Double = 0
    var drawSmoothSpeed: Float = 0
    var drawLastActivityTime: CFTimeInterval = 0
    var drawVisualBars: [Float] = Array(repeating: 0, count: 21)
    var avgSensorSizeBaseline: Float = 1.4 // #74 sensor-normalized pressure baseline

    let drawQueue = DispatchQueue(label: "com.vibepad.draw", qos: .userInteractive)
    var drawTimer: DispatchSourceTimer?
    var drawTimerRunning: Bool = false
    var drawPointerMonitorGlobal: Any?
    var drawPointerMonitorLocal: Any?

    // 4-Finger Tap Gesture state (VE-4 staggered touchdown fix)
    var fourFingerTapEnabled: Bool = false
    var tapGestureActive: Bool = false
    var tapWindowStarted: Bool = false
    var tapInvalidated: Bool = false
    var tapStartTime: CFTimeInterval = 0
    var tapMaxFingers: Int = 0
    var tapLastFireTime: CFTimeInterval = 0
    var tapAnchors: [TapAnchorSlot] = Array(repeating: TapAnchorSlot(), count: 5)

    // #115 Real-Life Material Scroller (Knurled Steel Watch Crown) state
    var scrollerHapticsEnabled: Bool = false
    var scrollerIntensity: Float = 0.72
    var scrollAccumY: Float = 0
    var scrollPrevCentroidY: Float = 0
    var scrollTwoFingerActive: Bool = false
    var scrollVelocityEMA: Float = 0
    var scrollLastTime: CFTimeInterval = 0
    var scrollCoastVelocity: Float = 0
    var scrollCoastActive: Bool = false
    var scrollLastDetentTime: CFTimeInterval = 0

    // Serialized Mac Haptics & Confirmation Queue (VE-5 & #118 zero usleep)
    let macHapticQueue = DispatchQueue(label: "com.vibepad.machaptics", qos: .userInteractive)
    var macHapticSeq: UInt64 = 0
    private var selfTestGen: UInt64 = 0
    private var lastSliderDetentTime: CFTimeInterval = 0

    // Real Trackpad Health & Actuator Telemetry (dedicated unfair lock, zero contention with hot path)
    private var telemetryLock = os_unfair_lock()
    private var sessionPulseCount: UInt64 = 0
    private var totalPlayErrorCount: UInt64 = 0
    private var totalElidedSustainCount: UInt64 = 0
    private var totalDuckSkippedCount: UInt64 = 0
    private var lastPulseWallTime: CFTimeInterval = 0
    private var avgFrameIntervalMs: Double = 0
    private var frameJitterMs: Double = 0
    private var dutyCycleEMA: Float = 0
    private var lastActuateComputeMs: Double = 0
    private var pulseTimestamps: [CFTimeInterval] = Array(repeating: 0, count: 16)
    private var pulseTimestampCursor: Int = 0
    private var pulseTimestampFilled: Int = 0

    // Callbacks
    var onDrawTelemetry: (@Sendable (DrawTelemetry) -> Void)?
    var onFourFingerTap: (@Sendable () -> Void)?
    var onMacHapticPulse: (@Sendable (Float, Double, String) -> Void)?

    // C-compatible MultitouchSupport contact frame callback (zero heap allocations, #123 active trackpad)
    static let mtFrameCallback: FrameCallback = { device, data, count, _, _ in
        TouchCallbackRegistry.shared.current?.ingestMultitouchFrame(device: device, data: data, count: Int(count))
        return 0
    }

    var isAvailable: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return mockHardwareMode || motorPointer != nil
    }

    var liveTelemetry: (hz: Double, level: Float, ducked: Bool, dropBloom: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return (_lastFrequencyHz, _lastOutputLevel, _isDucked, _lastDropBloom)
    }

    init(skipHardwareInit: Bool = false) {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        self.ticksPerSecond = 1e9 * Double(tb.denom) / Double(max(1, tb.numer))

        if skipHardwareInit {
            self.frameworkHandle = nil
            self.mtCreateList = nil; self.mtGetID = nil; self.mtIsBuiltIn = nil
            self.mtActuatorCreate = nil; self.mtActuatorOpen = nil; self.mtActuatorClose = nil
            self.mtActuationCreate = nil; self.mtActuationPlay = nil
            self.mtRegisterCallback = nil; self.mtUnregisterCallback = nil
            self.mtDeviceStart = nil; self.mtDeviceStop = nil
            return
        }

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
        setScrollerHapticsEnabled(false)
        stopDrawMode()
        removeClickDuckMonitors()
        closeMotor()
    }

    func configureMockHardwareForTesting() {
        os_unfair_lock_lock(&lock)
        mockHardwareMode = true
        os_unfair_lock_unlock(&lock)
    }

    func setThermalCritical(_ critical: Bool) {
        os_unfair_lock_lock(&lock)
        thermalCritical = critical
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Pure Safety Validator & Physics Curves (Production + Unit/Fuzz Testing)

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

    /// #71 Taptic Resonance Equalizer (strictly < 90 Hz, max +6%): subtle inverse motor roll-off
    /// compensation for deep sub-bass without overdriving upper-bass or adding mechanical roughness.
    @inline(__always)
    static func tapticResonanceEQ(forHz hz: Double) -> Float {
        let clamped = max(60.0, min(215.0, hz.isFinite ? hz : 100.0))
        if clamped >= 90.0 { return 1.0 }
        let t = Float((90.0 - clamped) / 30.0) // 0 at 90 Hz -> 1 at 60 Hz
        return 1.0 + 0.06 * t * t
    }

    /// #1 Soft-Knee Mastering Limiter: pure 1:1 V4 linear headroom up to `0.86 * cap` (`0.774` for `0.90`),
    /// gliding stacked Drop-Bloom peaks smoothly into `0.86 * cap ... cap` with zero hard clipping or buzz.
    @inline(__always)
    static func softKneeLimit(_ value: Float, cap: Float) -> Float {
        let safeCap = vibeSanitizeFloat(cap, min: 0.0, max: hardMaxLevel, fallback: hardMaxLevel)
        let x = vibeSanitizeFloat(value, min: 0.0, max: 4.0, fallback: 0.0)
        let knee = safeCap * 0.86
        if x <= knee || safeCap <= knee + 1e-4 {
            return min(x, safeCap)
        }
        let headroom = safeCap - knee
        let excess = (x - knee) / headroom
        let compressed = knee + headroom * tanhf(excess)
        return vibeSanitizeFloat(compressed, min: 0.0, max: safeCap)
    }

    // MARK: - Device Management (VE-2 Recovery & #123 Active-Trackpad Routing)

    @discardableResult
    func openMotor(preferredDeviceID: UInt64? = nil, forceReopen: Bool = false) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if mockHardwareMode { return true }
        if !forceReopen && motorPointer != nil && (preferredDeviceID == nil || preferredDeviceID == motorDeviceID) {
            return true
        }

        if forceReopen || (preferredDeviceID != nil && preferredDeviceID != motorDeviceID) {
            if let old = motor { _ = mtActuatorClose?(old) }
            motor = nil
            motorPointer = nil
            motorDeviceID = 0
        }

        guard let mtCreateList, let mtGetID, let mtActuatorCreate, let mtActuatorOpen,
              mtActuationCreate != nil, mtActuationPlay != nil else {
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

        let ordered = candidates.sorted { lhs, rhs in
            if let pref = preferredDeviceID {
                if lhs.id == pref && rhs.id != pref { return true }
                if rhs.id == pref && lhs.id != pref { return false }
            }
            return lhs.builtIn && !rhs.builtIn
        }

        for dev in ordered {
            if let ref = mtActuatorCreate(dev.id)?.takeRetainedValue(), mtActuatorOpen(ref) == 0 {
                motor = ref
                motorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
                motorDeviceID = dev.id
                isBuiltInTrackpad = dev.builtIn
                consecutivePlayErrors = 0
                statusMessage = nil
                return true
            }
        }

        statusMessage = "Trackpad found, but no Force Touch motor available."
        return false
    }

    /// VE-2 wake recovery: refreshes MT device list, reopens actuator if stale, and re-anchors MT callbacks.
    func handleSystemWake() {
        _ = openMotor(forceReopen: true)
        os_unfair_lock_lock(&lock)
        let wasReg = mtCallbacksRegistered
        os_unfair_lock_unlock(&lock)
        if wasReg {
            unregisterMultitouchCallbacks()
            reconcileMultitouchSubscription()
        }
    }

    func closeMotor() {
        stopPitchSyncVocalLoop()
        setFourFingerTapEnabled(false)
        setScrollerHapticsEnabled(false)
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

        if let ref { _ = mtActuatorClose?(ref) }
    }

    func resetEnvelopes() {
        stopPitchSyncVocalLoop()
        os_unfair_lock_lock(&musicTickLock)
        defer { os_unfair_lock_unlock(&musicTickLock) }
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
        kickStageFrame = 99
        kickStagePeak = 0
        cinemaStageFrame = 99
        cinemaStagePeak = 0
        lastPrimaryTransientTime = -10.0
        smooth808Hz = 78.0
        wasVocalVoiced = false
        vocalSnapshot = VocalVoiceSnapshot()
        wasFrameSilent = true
        envelopesSettledSilent = true
        isMusicActivelyPlaying = false
        silenceStartTime = CACurrentMediaTime()
        fadeInProgress = velvetFadeInEnabled ? 0.0 : 1.0
        _lastFrequencyHz = 0
        _lastOutputLevel = 0
        _lastDropBloom = 0
        os_unfair_lock_unlock(&lock)
    }

    func setVelvetFadeInEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        velvetFadeInEnabled = enabled
        if !enabled { fadeInProgress = 1.0 }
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
        pendingElasticSnap = 0
        activePadIndex = -1
        for i in 0..<padVoiceGens.count { padVoiceGens[i] &+= 1 }
        rippleEnergy = 0
        rippleNextRingIndex = 99
        drawRippleDragAccum = 0
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Auto-Duck on Click / Drag (VE-1 Stuck-Press Fix & #73 ~60 ms Zero-Click Re-Entry)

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

        // VE-4: gate tapInvalidated on fourFingerTapEnabled
        if fourFingerTapEnabled && (event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown) {
            tapInvalidated = true
        }

        if drawModeActive {
            _isDucked = false
            return
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            pointerPressed = true
            pointerPressedAt = now
            duckUntilTime = max(duckUntilTime, now + 0.28)
            duckGain = 0
            _isDucked = true

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            pointerPressed = true
            pointerPressedAt = now
            duckUntilTime = max(duckUntilTime, now + 0.24)
            duckGain = 0
            _isDucked = true

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            pointerPressed = false
            pointerPressedAt = 0
            duckUntilTime = max(duckUntilTime, now + 0.14)

        case .pressure:
            if event.stage > 0 || event.pressure > 0.08 {
                duckUntilTime = max(duckUntilTime, now + 0.22)
                duckGain = 0
                _isDucked = true
            }

        default:
            break
        }
    }

    /// VE-1: Reconciles potentially missed mouse-up events (Secure Input / sleep / Mission Control).
    private func isActivelyDuckedLocked(now: CFTimeInterval) -> Bool {
        if pointerPressed {
            let heldTooLong = (now - pointerPressedAt) > 2.5
            let pastDuckWindow = now >= duckUntilTime
            if heldTooLong || (pastDuckWindow && NSEvent.pressedMouseButtons == 0) {
                pointerPressed = false
                pointerPressedAt = 0
            }
        }
        return pointerPressed || (now < duckUntilTime)
    }

    // MARK: - Perceptual Tactile Intensity Curve

    func applyPerceptualCurve(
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
        let env = vibeSanitizeFloat(envelopeGain, min: 0.0, max: 1.35)

        guard u > 0.005, raw > 0.030, env > 0.005 else { return 0.0 }

        let perceptualGain: Float = 0.20 + 0.80 * powf(u, 0.66)
        let lowRangeFactor = max(0.0, 1.0 - (u / 0.55))
        let transientBoost: Float = 1.0 + lowRangeFactor * 0.44 * min(1.0, trans * 1.25)

        let shapedStrength = min(1.0, raw * transientBoost)
        let scaled = shapedStrength * cap * perceptualGain

        let activityFactor = min(1.0, (raw - 0.030) * 2.8)
        let minFloor = (0.095 + 0.055 * min(1.0, u * 3.5)) * activityFactor * (0.65 + 0.35 * trans)

        let lifted = max(scaled, minFloor)
        return Self.softKneeLimit(lifted * env, cap: cap)
    }

    // MARK: - Dedicated Pitch-Synchronous Velvet Voice Thread (#97 0% Idle CPU Semaphore Park, Zero usleep)

    private func ensurePitchSyncVocalLoopRunning() {
        os_unfair_lock_lock(&lock)
        let alreadyRunning = vocalThreadRunning
        if !alreadyRunning {
            vocalThreadStopRequested = false
            vocalThreadRunning = true
        }
        os_unfair_lock_unlock(&lock)

        if alreadyRunning {
            vocalWakeSemaphore.signal() // Wake immediately if parked!
            return
        }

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
        vocalWakeSemaphore.signal()
    }

    /// Kernel Mach absolute deadline wait — zero `usleep` calls (#118).
    private func waitUntilMach(_ targetTicks: UInt64) {
        let nowTicks = mach_absolute_time()
        guard targetTicks > nowTicks else { return }
        _ = mach_wait_until(targetTicks)
    }

    private func runPitchSyncVocalLoop() {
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
            let mock = mockHardwareMode
            let ducked = isActivelyDuckedLocked(now: now)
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
                os_unfair_lock_unlock(&lock)

                // #97: Park at 0.0% CPU on DispatchSemaphore until next vocal frame (or auto-exit after 0.35 s idle)
                let res = vocalWakeSemaphore.wait(timeout: .now() + .milliseconds(350))
                if res == .timedOut {
                    os_unfair_lock_lock(&lock)
                    let stillSilent = !vocalSnapshot.active || (CACurrentMediaTime() - vocalSnapshot.updatedAt) > 0.25 || vocalThreadStopRequested
                    if stillSilent {
                        vocalThreadRunning = false
                        vocalThread = nil
                        os_unfair_lock_unlock(&lock)
                        return
                    }
                    os_unfair_lock_unlock(&lock)
                }
                nextFireTick = mach_absolute_time()
                continue
            }
            os_unfair_lock_unlock(&lock)

            guard mock || ptr != nil else {
                _ = vocalWakeSemaphore.wait(timeout: .now() + .milliseconds(25))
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
                        let maxDF0 = max(6.0, lastStepSec * 2800.0)
                        let maxDF1 = max(18.0, lastStepSec * 6500.0)
                        let maxDF2 = max(32.0, lastStepSec * 11500.0)
                        curF0 += max(-maxDF0, min(maxDF0, (snap.f0 - curF0) * freqAlpha))
                        curF1 += max(-maxDF1, min(maxDF1, (snap.f1 - curF1) * freqAlpha))
                        curF2 += max(-maxDF2, min(maxDF2, (snap.f2 - curF2) * freqAlpha))

                        let lvlTau = snap.vocalLevel > curLevel ? 0.008 : 0.016
                        let lvlAlpha = Float(1.0 - exp(-lastStepSec / lvlTau))
                        curLevel += (snap.vocalLevel - curLevel) * lvlAlpha
                    }

                    // #95 Extended pitch tracking (75–680 Hz); glottal pulse rate caps smoothly at 340 Hz
                    let pitchF0 = vibeSanitizeDouble(curF0, min: 75.0, max: 680.0, fallback: 165.0)
                    let pulseRateHz = min(340.0, pitchF0 > 340.0 ? pitchF0 * 0.5 : pitchF0)
                    let period = 1.0 / max(75.0, pulseRateHz)
                    let ms = min(15.0, max(3.4, period * 1360.0))

                    // #33 Singer Vibrato Wave modulates F1/F2 formant tilt gently
                    let vibTilt = 1.0 + Double(snap.vibratoWave) * 0.06
                    let safeF1 = vibeSanitizeDouble(curF1, min: 235.0, max: 920.0, fallback: 500.0)
                    let safeF2 = vibeSanitizeDouble(curF2, min: 620.0, max: 2320.0, fallback: 1480.0)

                    let f1W = max(0.24, snap.amp1 * 0.96)
                    let f2Tilt = (1.40 + 0.55 * min(1.0, max(0.0, (safeF2 - 750.0) / 1550.0))) * vibTilt
                    let f2W = max(0.26, snap.amp2 * f2Tilt)

                    if snap.isFullSong && (snap.lowAnchorStrength > 0.14 || snap.snareSnapStrength > 0.20) {
                        // VE-6 fix: fuse percussive snare snap OR deep kick anchor cleanly alongside vocals!
                        let useSnare = snap.snareSnapStrength > 0.24 && snap.snareSnapStrength >= snap.lowAnchorStrength
                        let anchorHz = useSnare ? snap.snareSnapHz : snap.lowAnchorHz
                        let anchorW = Double(0.38 + max(snap.lowAnchorStrength, snap.snareSnapStrength) * 0.36)
                        actuate3Direct(
                            ptr: ptr,
                            templates: vocalCFTemplates,
                            h1: anchorHz, a1: anchorW,
                            h2: safeF1, a2: f1W * 0.72,
                            h3: safeF2, a3: f2W * 0.68,
                            durationMs: ms,
                            level: min(FeelPreset.fullSong.maxStrengthCap, curLevel),
                            allowVocalFormants: true
                        )
                    } else {
                        let chestHz = max(115.0, min(260.0, pulseRateHz))
                        actuate3Direct(
                            ptr: ptr,
                            templates: vocalCFTemplates,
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
                    actuate2Direct(
                        ptr: ptr,
                        templates: vocalCFTemplates,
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

    // MARK: - Musical Tactile, Studio Rig, Genre & Physics Engine (100 Hz)

    func processTick(
        frame: TactileFrame,
        preset: FeelPreset,
        userIntensity: Float,
        dt: Float = 0.010,
        velvetFadeInGain: Float? = nil,
        studioPreset: StudioPresetConfig? = nil
    ) {
        _ = evaluateMusicTick(
            frame: frame,
            preset: preset,
            userIntensity: userIntensity,
            dt: dt,
            velvetFadeInGain: velvetFadeInGain,
            studioPreset: studioPreset,
            fireHardware: true
        )
    }

    /// Deterministic testing hook: runs the exact production physics & safety pipeline and returns
    /// the sanitized actuation (without needing physical Force Touch hardware).
    @discardableResult
    func computeTickForTesting(
        frame: TactileFrame,
        preset: FeelPreset,
        userIntensity: Float,
        dt: Float = 0.010,
        velvetFadeInGain: Float? = 1.0,
        studioPreset: StudioPresetConfig? = nil
    ) -> SanitizedActuation? {
        evaluateMusicTick(
            frame: frame,
            preset: preset,
            userIntensity: userIntensity,
            dt: dt,
            velvetFadeInGain: velvetFadeInGain,
            studioPreset: studioPreset,
            fireHardware: false
        )
    }

    private func evaluateMusicTick(
        frame: TactileFrame,
        preset: FeelPreset,
        userIntensity: Float,
        dt: Float,
        velvetFadeInGain: Float?,
        studioPreset: StudioPresetConfig?,
        fireHardware: Bool
    ) -> SanitizedActuation? {
        os_unfair_lock_lock(&musicTickLock)
        defer { os_unfair_lock_unlock(&musicTickLock) }
        let now = CACurrentMediaTime()
        let safeDt = vibeSafeDt(Double(dt))
        let safeIntensity = vibeSanitizeFloat(userIntensity, min: 0.0, max: 1.0)

        os_unfair_lock_lock(&lock)
        if drawModeActive {
            os_unfair_lock_unlock(&lock)
            return nil
        }

        let ptr = motorPointer
        let mock = mockHardwareMode
        let thermal = thermalCritical
        let activelyDucked = isActivelyDuckedLocked(now: now)
        _isDucked = activelyDucked

        if activelyDucked {
            duckGain = 0.0
            vocalSnapshot.active = false
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            _lastDropBloom = 0
            os_unfair_lock_unlock(&lock)
            if !frame.isSilent && safeIntensity > 0.005 {
                os_unfair_lock_lock(&telemetryLock)
                totalDuckSkippedCount &+= 1
                os_unfair_lock_unlock(&telemetryLock)
            }
            return nil
        } else {
            // #73 Zero-Click Smart Auto-Duck Re-Entry (~60 ms smooth beat-synced ramp)
            let rampDuration: Float = (frame.kickOnset > 0.25 && frame.beatConfidence > 0.6) ? 0.045 : 0.060
            duckGain = min(1.0, duckGain + safeDt / rampDuration)
        }

        if frame.isSilent || frame.isCalibratingMic || safeIntensity <= 0.005 {
            isMusicActivelyPlaying = false
            if !wasFrameSilent {
                wasFrameSilent = true
                silenceStartTime = now
            }
            if !envelopesSettledSilent {
                let d78 = vibeDecay(safeDt, tau: 0.040)
                let d72 = vibeDecay(safeDt, tau: 0.030)
                kickEnvelope *= d78
                rhythmEnvelope *= d72
                subEnvelope *= vibeDecay(safeDt, tau: 0.045)
                dropBloomEnvelope *= vibeDecay(safeDt, tau: 0.050)
                cinemaLFEEnvelope *= vibeDecay(safeDt, tau: 0.058)
                cinemaImpactEnvelope *= d72
                vocalEnvelope *= d78
                syllableEnvelope *= d72
                let maxEnv = max(
                    max(kickEnvelope, rhythmEnvelope),
                    max(max(subEnvelope, dropBloomEnvelope), max(cinemaLFEEnvelope, max(cinemaImpactEnvelope, vocalEnvelope)))
                )
                if maxEnv < 1e-4 {
                    kickEnvelope = 0; rhythmEnvelope = 0; subEnvelope = 0
                    dropBloomEnvelope = 0; cinemaLFEEnvelope = 0; cinemaImpactEnvelope = 0
                    vocalEnvelope = 0; syllableEnvelope = 0
                    kickStageFrame = 99; cinemaStageFrame = 99
                    envelopesSettledSilent = true
                }
            }
            wasVocalVoiced = false
            vocalSnapshot.active = false
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            _lastDropBloom = 0
            os_unfair_lock_unlock(&lock)
            return nil
        }

        isMusicActivelyPlaying = true
        envelopesSettledSilent = false
        if wasFrameSilent {
            wasFrameSilent = false
            if velvetFadeInEnabled && (now - silenceStartTime) >= 0.45 {
                fadeInProgress = 0.0
            }
        }

        let velvetGain: Float
        if let extFade = velvetFadeInGain {
            velvetGain = vibeSanitizeFloat(extFade, min: 0, max: 1, fallback: 1)
        } else if velvetFadeInEnabled && fadeInProgress < 1.0 {
            fadeInProgress = min(1.0, fadeInProgress + safeDt / 0.400)
            let t = fadeInProgress
            velvetGain = t * t * (3.0 - 2.0 * t)
        } else {
            velvetGain = 1.0
        }

        // Sanitize all frame inputs
        let fSub          = vibeSanitizeFloat(frame.subBass, min: 0, max: 1)
        let fKick         = vibeSanitizeFloat(frame.kickEnergy, min: 0, max: 1)
        let fRhythm       = vibeSanitizeFloat(frame.rhythmEnergy, min: 0, max: 1)
        let fKickOnset    = vibeSanitizeFloat(frame.kickOnset, min: 0, max: 1)
        let fRhythmOnset  = vibeSanitizeFloat(max(frame.rhythmOnset, frame.snareFlux * 0.92), min: 0, max: 1)
        let fDropBloom    = vibeSanitizeFloat(frame.dropBloom, min: 0, max: 1)
        let fClapOnset    = vibeSanitizeFloat(frame.clapOnset, min: 0, max: 1)
        let fClapBright   = vibeSanitizeFloat(frame.clapBrightness, min: 0, max: 1, fallback: 0.5)
        let fCinemaLFE    = vibeSanitizeFloat(frame.cinemaLFE, min: 0, max: 1)
        let fCinemaImp    = vibeSanitizeFloat(frame.cinemaImpact, min: 0, max: 1)
        let fVocal        = vibeSanitizeFloat(frame.vocalEnergy, min: 0, max: 1)
        let fSyllable     = vibeSanitizeFloat(frame.syllableOnset, min: 0, max: 1)
        let fConsonant    = vibeSanitizeFloat(frame.consonantEnergy, min: 0, max: 1)
        let fBassCentHz   = vibeSanitizeDouble(frame.bassCentroidHz, min: 30, max: 220, fallback: 78)
        let f808Hz        = vibeSanitizeDouble(frame.melodic808Hz, min: 60, max: 115, fallback: 78)
        let fThinRest     = vibeSanitizeFloat(frame.thinBassRestoration, min: 0, max: 1)
        let fSubTight     = vibeSanitizeFloat(frame.subBassTightness, min: 0, max: 1)
        let fHiHat        = vibeSanitizeFloat(frame.hiHatShimmer, min: 0, max: 1)
        let fWidth        = vibeSanitizeFloat(frame.stereoWidth, min: 0, max: 1)
        let fWarmth       = vibeSanitizeFloat(frame.harmonicWarmth, min: 0, max: 1)
        let fDensity      = vibeSanitizeFloat(frame.onsetDensity, min: 0, max: 1)
        let fSwing        = vibeSanitizeFloat(frame.swingRatio, min: 0.5, max: 0.72, fallback: 0.5)
        let fRiser        = vibeSanitizeFloat(frame.riserTension, min: 0, max: 1)
        let fCountdown    = vibeSanitizeFloat(frame.countdownPulse, min: 0, max: 1)
        let fTapeDive     = vibeSanitizeFloat(frame.tapeStopDive, min: 0, max: 1)
        let fClimax       = vibeSanitizeFloat(frame.climaxLift, min: 0, max: 1)
        let fSatin        = vibeSanitizeFloat(frame.cymbalSatinTail, min: 0, max: 1)
        let fVibrato      = vibeSanitizeFloat(frame.vibratoWave, min: -1, max: 1)
        let fGuitar       = vibeSanitizeFloat(frame.guitarCrunch, min: 0, max: 1)
        let fOrch         = vibeSanitizeFloat(frame.orchestralSwell, min: 0, max: 1)
        let fPluck        = vibeSanitizeFloat(frame.pluckOnset, min: 0, max: 1)
        let fBrickwall    = vibeSanitizeFloat(frame.brickwallFlux, min: 0, max: 1)
        let fLogDrumHz    = vibeSanitizeDouble(frame.logDrumGlideHz, min: 0, max: 150, fallback: 0)
        let fAmbient      = vibeSanitizeFloat(frame.ambientDrift, min: 0, max: 1)
        let fRoomInstHz   = vibeSanitizeDouble(frame.roomInstrumentHz, min: 0, max: 150, fallback: 0)
        let fBeatbox      = vibeSanitizeFloat(frame.beatboxSnap, min: 0, max: 1)

        // Priority Live Mic Clap / Desk-Tap (#35 wood thud 68 Hz vs knuckle/nail tick 188 Hz)
        if frame.isLiveMic && fClapOnset > 0.25 && (now - lastClapRippleTime) > 0.14 {
            lastClapRippleTime = now
            let tapHz = 68.0 + Double(fClapBright) * 120.0 // 68 Hz wood thud -> 188 Hz sharp tap (#35)
            let tapBody = max(62.0, tapHz * 0.52)
            let clapCap: Float = (preset == .lyrics || preset == .subtle)
                ? preset.maxStrengthCap
                : min(0.86, max(0.64, preset.maxStrengthCap))
            let rippleLevel = applyPerceptualCurve(
                rawStrength: min(1.0, 0.56 + fClapOnset * 0.44),
                transientEnergy: 1.0,
                presetCap: clapCap,
                userIntensity: safeIntensity,
                envelopeGain: duckGain
            )
            let clean = Self.sanitizeActuation(
                tones: [(hz: tapHz, amp: 0.66), (hz: tapBody, amp: 0.34)],
                durationMs: 16.0 - Double(fClapBright) * 4.5,
                level: rippleLevel,
                allowVocalFormants: false
            )
            if let clean {
                _lastOutputLevel = clean.level
                _lastFrequencyHz = tapHz
                _lastDropBloom = 0
                os_unfair_lock_unlock(&lock)
                if fireHardware && (mock || ptr != nil) {
                    fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: now)
                }
                return clean
            }
        }

        // 1. Update dt-invariant envelopes & critically damped multi-stage state machines
        let freshHardKick = fKickOnset > 0.28 && fKickOnset >= kickEnvelope * 0.85
        if fKickOnset > kickEnvelope {
            kickPitchPhase = 0.0
            kickEnvelope = min(1.0, fKickOnset)
            if fKickOnset > 0.24 { lastPrimaryTransientTime = now }
            if freshHardKick {
                kickStageFrame = 0
                kickStagePeak = fKickOnset
            }
        } else {
            kickEnvelope *= vibeDecay(safeDt, tau: 0.044)
            kickPitchPhase += Double(safeDt)
            if kickStageFrame < 30 { kickStageFrame += 1 }
        }

        if fRhythmOnset > rhythmEnvelope {
            rhythmEnvelope = min(1.0, fRhythmOnset)
            if fRhythmOnset > 0.24 { lastPrimaryTransientTime = now }
        } else {
            rhythmEnvelope *= vibeDecay(safeDt, tau: 0.024)
        }

        // #13 Subtle studio sidechain separation (0.90 on frame 1 only when deep sub is heavy)
        // + conservative thin-bass lift strictly when sub-bass is genuinely thin (< 0.25).
        let sidechainDuck: Float = (kickStageFrame == 1 && kickStagePeak > 0.55 && fSub > 0.45) ? 0.90 : 1.0
        let thinLift: Float = fSub < 0.25 ? fThinRest * 0.10 : 0.0
        let restoredSub = min(1.0, fSub + thinLift)
        let subTarget = powf(restoredSub, 1.20) * sidechainDuck
        let subRelTau: Float = 0.062 - fSubTight * 0.014 // Critically damped decay (48–62 ms, zero muddy tail)
        subEnvelope += (subTarget - subEnvelope) * vibeAlpha(safeDt, tau: subTarget > subEnvelope ? 0.012 : subRelTau)

        // Drop-Bloom + subtle #55 Climax + #75 Downbeat accent (strictly capped at V4's clean 1.18x headroom!)
        dropBloomEnvelope += (fDropBloom - dropBloomEnvelope) * vibeAlpha(safeDt, tau: fDropBloom > dropBloomEnvelope ? 0.018 : 0.380)
        let downbeatBoost: Float = (frame.isDownbeat && frame.beatConfidence > 0.65) ? 1.05 : 1.0
        let preDropBreath: Float = frame.preDropSilence ? 0.88 : (fRiser > 0.65 && fDropBloom < 0.15 ? 0.94 : 1.0)
        let dynamicBoost: Float = min(1.18, (1.0 + dropBloomEnvelope * 0.16 + fClimax * 0.04) * downbeatBoost * preDropBreath)
        _lastDropBloom = dropBloomEnvelope

        // Cinema LFE + #34 IMAX Two-Stage Explosion state machine
        let lfeTarget = powf(fCinemaLFE, 1.10)
        cinemaLFEEnvelope += (lfeTarget - cinemaLFEEnvelope) * vibeAlpha(safeDt, tau: lfeTarget > cinemaLFEEnvelope ? 0.016 : 0.095)

        if fCinemaImp > cinemaImpactEnvelope {
            cinemaImpactEnvelope = min(1.0, fCinemaImp)
            if preset == .cinema {
                kickPitchPhase = 0.0
                if fCinemaImp > 0.35 {
                    cinemaStageFrame = 0
                    cinemaStagePeak = fCinemaImp
                }
            }
        } else {
            cinemaImpactEnvelope *= vibeDecay(safeDt, tau: 0.038)
            if cinemaStageFrame < 30 { cinemaStageFrame += 1 }
        }

        // Velvet Voice natural vocal dynamics (#95 75–680 Hz)
        let vocalGateRamp = max(0.0, min(1.0, (fVocal - 0.060) / 0.085))
        let vocalGateTarget: Float = vocalGateRamp > 0.001 ? powf(fVocal, 0.68) * vocalGateRamp : 0.0
        vocalEnvelope += (vocalGateTarget - vocalEnvelope) * vibeAlpha(safeDt, tau: vocalGateTarget > vocalEnvelope ? 0.008 : 0.026)

        if fSyllable > syllableEnvelope { syllableEnvelope = min(1.0, fSyllable) }
        else { syllableEnvelope *= vibeDecay(safeDt, tau: 0.028) }

        let freshVoicedOnset = frame.isVoiced && !wasVocalVoiced
        wasVocalVoiced = frame.isVoiced
        if freshVoicedOnset { vocalOnsetSeq &+= 1 }
        if fVocal > 0.060 {
            smoothF0 = vibeSanitizeDouble(frame.vocalPitchHz, min: 75, max: 680, fallback: smoothF0)
            smoothF1 = vibeSanitizeDouble(frame.f1Hz, min: 235, max: 920, fallback: smoothF1)
            smoothF2 = vibeSanitizeDouble(frame.f2Hz, min: 620, max: 2320, fallback: smoothF2)
        }

        // 2. Low-end tactile frequencies (60–215 Hz) with smoothed melodic 808 glide (zero FM jitter)
        smooth808Hz += (f808Hz - smooth808Hz) * Double(vibeAlpha(safeDt, tau: 0.035))
        let normalizedBassPitch = max(0.0, min(1.0, (fBassCentHz - 38.0) / 115.0))
        let bloomDeepShift = Double(dropBloomEnvelope) * 5.5
        let baseBodyHz = max(Self.minTactileHz, 62.0 + normalizedBassPitch * 38.0 - bloomDeepShift)
        // Smoothly blend melodic 808 pitch (60–115 Hz) only when sustained sub-bass is present
        var bodyHz = fSub > 0.28 ? (baseBodyHz * 0.48 + smooth808Hz * 0.52) : baseBodyHz
        if fLogDrumHz >= 60.0 { bodyHz = bodyHz * 0.35 + fLogDrumHz * 0.65 }
        if fTapeDive > 0.15 { bodyHz = bodyHz * (1.0 - Double(fTapeDive) * 0.55) + 60.0 * Double(fTapeDive) * 0.55 }
        bodyHz = max(Self.minTactileHz, min(145.0, bodyHz))

        let lowResonanceLift = Double(max(0.0, 1.0 - safeIntensity / 0.45)) * 14.0
        var kickHz = max(Self.minTactileHz, 66.0 + 76.0 * exp(-kickPitchPhase / 0.020) + lowResonanceLift - bloomDeepShift * 0.6)
        if fTapeDive > 0.15 { kickHz = max(60.0, kickHz - Double(fTapeDive) * 35.0) }

        // #18 Double-Time AutoFeel + #78 Sub-Bass Tightness: keep V4's clean 15.5–17.5 ms impulse window
        let densityShorten = frame.beatBPM > 150.0 ? Double(fDensity) * 1.8 : Double(fDensity) * 0.8
        let tightnessShorten = Double(fSubTight) * 1.2
        let thermalScale: Float = thermal ? 0.80 : 1.0 // #44 micro-pulse relief strictly at .critical

        // 3. Branch A: Custom Vibe Studio Rig override (`studioPreset != nil`)
        if let rig = studioPreset {
            vocalSnapshot.active = false
            let subPart = subEnvelope * rig.subWeight * 0.92
            let snapPart = max(kickEnvelope, rhythmEnvelope) * rig.snapWeight * 0.96
            let vocPart = vocalEnvelope * rig.vocalWeight * 0.85
            let rawStrength = min(1.0, max(max(subPart, snapPart), vocPart) * 0.82 + min(subPart, snapPart) * 0.24)
            let rigBloomBoost: Float = 1.0 + dropBloomEnvelope * (0.28 * rig.dropBoost)
            let biasHz = Double(rig.pitchBiasHz)
            let h1 = max(60.0, min(200.0, biasHz * 0.60 + bodyHz * 0.40))
            let h2 = max(64.0, min(212.0, (rhythmEnvelope > 0.20 ? 178.0 : h1 * 1.48)))
            let a1 = Double(0.55 + rig.subWeight * 0.25)
            let a2 = Double(0.25 + rig.snapWeight * 0.35)
            let eq = Self.tapticResonanceEQ(forHz: h1)
            let level = applyPerceptualCurve(
                rawStrength: rawStrength,
                transientEnergy: max(kickEnvelope, rhythmEnvelope),
                presetCap: Self.hardMaxLevel,
                userIntensity: safeIntensity,
                envelopeGain: duckGain * velvetGain * rigBloomBoost * eq
            )
            let clean = Self.sanitizeActuation(
                tones: [(hz: h1, amp: a1), (hz: h2, amp: a2)],
                durationMs: max(11.5, 17.5 - densityShorten),
                level: level,
                allowVocalFormants: false
            )
            _lastOutputLevel = clean?.level ?? 0
            _lastFrequencyHz = clean != nil ? h1 : 0
            os_unfair_lock_unlock(&lock)
            if let clean, fireHardware && (mock || ptr != nil) {
                fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: kickEnvelope < 0.15, now: now)
            }
            return clean
        }

        // 4. Branch B: Pitch-Synchronous Velvet Voice Modes (`Lyrics` & `Full Song` when singing)
        if preset == .lyrics {
            // Strictly <= 0.48 cap; #33 Vibrato + #17 Acoustic Ballad Warmth when drumless
            let vocalRaw = min(1.0, vocalEnvelope * 0.92 + syllableEnvelope * 0.14)
            let consonantRaw = (!frame.isVoiced && fConsonant > 0.18) ? min(1.0, powf(fConsonant, 0.72) * 0.65) : 0.0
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
                vibratoWave: fVibrato,
                consonantHz: vibeSanitizeDouble(frame.consonantHz, min: 1650, max: 2350, fallback: 2050),
                consonantLevel: consonantLevel,
                vocalLevel: vocalLevel,
                lowAnchorHz: 0,
                lowAnchorStrength: 0,
                snareSnapHz: 0,
                snareSnapStrength: 0,
                updatedAt: now
            )

            _lastOutputLevel = max(vocalLevel, consonantLevel)
            _lastFrequencyHz = activeNow ? (vocalSnapshot.voiced ? smoothF2 : vocalSnapshot.consonantHz) : 0
            os_unfair_lock_unlock(&lock)

            if activeNow && fireHardware { ensurePitchSyncVocalLoopRunning() }
            if activeNow {
                let chestHz = max(115.0, min(260.0, smoothF0 > 340 ? smoothF0 * 0.5 : smoothF0))
                return Self.sanitizeActuation(
                    tones: [(hz: chestHz, amp: 0.16), (hz: smoothF1, amp: 0.40), (hz: smoothF2, amp: 0.44)],
                    durationMs: 7.5,
                    level: min(FeelPreset.lyrics.maxStrengthCap, max(vocalLevel, consonantLevel)),
                    allowVocalFormants: true
                )
            }
            // #17 Ballad acoustic chord warmth gently fills silent-vocal piano intros in Lyrics (strictly <= 0.24)
            if fWarmth > 0.28 && fKickOnset < 0.15 && fSub < 0.20 {
                let warmLvl = min(0.24, fWarmth * 0.24 * velvetSliderGain * duckGain * velvetGain * thermalScale)
                let clean = Self.sanitizeActuation(tones: [(hz: 96.0, amp: 0.72), (hz: 144.0, amp: 0.28)], durationMs: 18.0, level: warmLvl, allowVocalFormants: false)
                if let clean, fireHardware && (mock || ptr != nil) {
                    fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: true, now: now)
                }
                return clean
            }
            return nil
        }

        if preset == .fullSong {
            let bassPart = max(kickEnvelope * 0.94, subEnvelope * 0.82)
            let rhythmPart = rhythmEnvelope * 0.84 + fRhythm * 0.18
            let vocalPresent = vocalEnvelope > 0.14 && frame.isVoiced

            if vocalPresent {
                // VE-6 fix: retain sharp chorus groove snap (`rhythmEnvelope`) alongside Velvet Voice + #16 Stereo Width
                let combinedRaw = min(1.0, max(max(bassPart, rhythmPart * 0.80), vocalEnvelope * 0.82) * 0.80 + min(bassPart, vocalEnvelope) * 0.22 + fWidth * 0.04)
                let finalLevel = applyPerceptualCurve(
                    rawStrength: combinedRaw,
                    transientEnergy: max(max(kickEnvelope, rhythmEnvelope), syllableEnvelope * 0.75),
                    presetCap: min(0.70, preset.maxStrengthCap),
                    userIntensity: safeIntensity,
                    envelopeGain: duckGain * velvetGain * dynamicBoost
                )
                let deepAnchorHz = kickEnvelope > 0.14 ? min(132.0, kickHz * 0.90) : bodyHz
                let snareHz = 178.0 + Double(fRhythm) * 26.0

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
                    vibratoWave: fVibrato,
                    consonantHz: 2050,
                    consonantLevel: 0,
                    vocalLevel: finalLevel,
                    lowAnchorHz: deepAnchorHz,
                    lowAnchorStrength: bassPart,
                    snareSnapHz: snareHz,
                    snareSnapStrength: rhythmEnvelope,
                    updatedAt: now
                )
                _lastOutputLevel = finalLevel
                _lastFrequencyHz = (kickEnvelope > 0.35) ? deepAnchorHz : (rhythmEnvelope > 0.30 ? snareHz : smoothF2)
                os_unfair_lock_unlock(&lock)

                if finalLevel >= 0.03 && fireHardware { ensurePitchSyncVocalLoopRunning() }
                if finalLevel >= 0.03 {
                    let anchorHz = (rhythmEnvelope > 0.24 && rhythmEnvelope >= bassPart) ? snareHz : deepAnchorHz
                    return Self.sanitizeActuation(
                        tones: [(hz: anchorHz, amp: 0.42), (hz: smoothF1, amp: 0.30), (hz: smoothF2, amp: 0.28)],
                        durationMs: 9.0,
                        level: finalLevel,
                        allowVocalFormants: true
                    )
                }
                return nil
            } else {
                vocalSnapshot.active = false
                let genreLift = max(fGuitar * 0.24, max(fOrch * 0.30, max(fPluck * 0.26, fBrickwall * 0.14)))
                let warmthBed = (kickEnvelope < 0.25 && rhythmEnvelope < 0.22) ? max(fWarmth * 0.26, fAmbient * 0.18) : 0
                let rawStrength = min(1.0, max(max(bassPart, rhythmPart), max(genreLift, warmthBed)) * 0.82 + subEnvelope * 0.18 + fWidth * 0.04)
                let deepAnchorHz = kickEnvelope > 0.14 ? min(134.0, kickHz * 0.92) : bodyHz
                let snareHz = 176.0 + Double(fRhythm) * 28.0
                let useSnare = rhythmEnvelope > 0.16
                let h1 = fRoomInstHz >= 60.0 ? fRoomInstHz : deepAnchorHz
                let h2 = useSnare ? snareHz : (fGuitar > 0.38 ? 128.0 : min(148.0, bodyHz * 1.50))
                let eq = Self.tapticResonanceEQ(forHz: h1)
                let finalLevel = applyPerceptualCurve(
                    rawStrength: rawStrength,
                    transientEnergy: max(kickEnvelope, rhythmEnvelope),
                    presetCap: preset.maxStrengthCap,
                    userIntensity: safeIntensity,
                    envelopeGain: duckGain * velvetGain * dynamicBoost * eq
                )

                // Whisper-clean micro-shimmer strictly in genuine breaks (>= 60 ms after primary kick/snare)
                let primaryBusy = kickEnvelope >= 0.22 || rhythmEnvelope >= 0.20 || (now - lastPrimaryTransientTime) < 0.060
                if !primaryBusy && finalLevel < 0.08 && (fHiHat > 0.36 || fSatin > 0.38) && (now - lastHiHatTickTime) > 0.075 {
                    lastHiHatTickTime = now
                    let isHat = fHiHat >= fSatin
                    let texHz: Double = isHat ? (194.0 + Double(fHiHat) * 16.0) : (168.0 + Double(fSatin) * 22.0)
                    let texCap: Float = isHat ? 0.10 : 0.09
                    let texLvl = min(texCap, (isHat ? fHiHat : fSatin) * texCap * safeIntensity * duckGain * velvetGain * thermalScale)
                    let clean = Self.sanitizeActuation(tones: [(hz: texHz, amp: 1.0)], durationMs: isHat ? 5.5 : 10.5, level: texLvl, allowVocalFormants: false)
                    _lastOutputLevel = clean?.level ?? 0
                    _lastFrequencyHz = clean != nil ? texHz : 0
                    os_unfair_lock_unlock(&lock)
                    if let clean, fireHardware && (mock || ptr != nil) {
                        fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: !isHat, now: now)
                    }
                    return clean
                }

                let a1 = useSnare ? 0.54 : 0.74
                let a2 = useSnare ? 0.46 : 0.26
                let durMs = max(13.5, (useSnare ? 15.5 : 17.5) - densityShorten * 0.6)
                let clean = finalLevel >= 0.035
                    ? Self.sanitizeActuation(tones: [(hz: h1, amp: a1), (hz: h2, amp: a2)], durationMs: durMs, level: finalLevel, allowVocalFormants: false)
                    : nil
                _lastOutputLevel = clean?.level ?? 0
                _lastFrequencyHz = clean != nil ? (useSnare && rhythmEnvelope > kickEnvelope ? snareHz : h1) : 0
                os_unfair_lock_unlock(&lock)
                if let clean, fireHardware && (mock || ptr != nil) {
                    fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: !useSnare && kickEnvelope < 0.15, now: now)
                }
                return clean
            }
        }

        // Non-vocal presets: park vocal thread
        vocalSnapshot.active = false

        var h1 = bodyHz, a1 = 1.0
        var h2 = 0.0, a2 = 0.0
        var toneCount = 1
        var rawStrength: Float = 0.0
        var transientEnergy: Float = 0.0
        var displayHz: Double = bodyHz
        var pulseDurationMs: Double = max(11.5, 17.5 - densityShorten * 0.7 - tightnessShorten * 0.5)
        var isSustainWave = false

        switch preset {
        case .bassOnly:
            // Pure V4-smooth deep kicks & melodic 808s (<= 140 Hz), critically damped with ZERO tail buzz!
            let brickwallLift: Float = (kickEnvelope < 0.45 && fKick > 0.68) ? fBrickwall * 0.08 : 0.0
            let kickWeight = kickEnvelope * 0.94 + powf(fKick, 1.38) * 0.30 + brickwallLift
            let subWeight  = subEnvelope * 0.86
            let combinedBass = max(subWeight, kickWeight) * 0.80 + min(subWeight, kickWeight) * 0.28
            rawStrength = combinedBass > 0.038 ? min(1.0, combinedBass) : 0.0
            transientEnergy = kickEnvelope

            // Continuous exponential kick glide (zero discontinuous Stage-0 pitch jump!)
            let clampedKickHz = min(140.0, max(62.0, kickHz * 0.92))
            toneCount = 2
            if kickEnvelope > 0.12 {
                h1 = clampedKickHz; a1 = Double(0.64 + kickEnvelope * 0.36)
                h2 = bodyHz;        a2 = Double(0.36 + subEnvelope * 0.42)
                displayHz = clampedKickHz
                pulseDurationMs = max(16.2, 17.5 - tightnessShorten * 0.6)
            } else {
                h1 = bodyHz; a1 = 0.78
                h2 = min(140.0, bodyHz * 1.48); a2 = 0.22
                displayHz = bodyHz
                pulseDurationMs = max(15.2, 17.5 - tightnessShorten * 0.8)
                isSustainWave = true
            }

        case .rhythmBass:
            // V4 silky contrast: 64–134 Hz kick/sub + 176–210 Hz crisp snare/clap + whisper-clean breaks
            let swingBoost: Float = (fSwing > 0.56 && frame.beatPhase > 0.45 && frame.beatPhase < 0.72) ? 1.06 : 1.0
            let deepWeight   = max(kickEnvelope * 0.96, subEnvelope * 0.84) + fKick * 0.16
            let grooveWeight = (rhythmEnvelope * 0.86 + powf(fRhythm, 1.42) * 0.20 + fBeatbox * 0.22) * swingBoost
            let crunchPluck  = max(fGuitar * 0.24, fPluck * 0.26)
            let combinedGroove = max(max(deepWeight, grooveWeight) * 0.80 + min(deepWeight, grooveWeight) * 0.28, crunchPluck)
            rawStrength = combinedGroove > 0.038 ? min(1.0, combinedGroove) : 0.0
            transientEnergy = max(kickEnvelope, rhythmEnvelope * 0.92)

            let snareHz = min(210.0, 176.0 + Double(fRhythm) * 30.0)
            let deepAnchorHz = kickEnvelope > 0.14 ? min(134.0, kickHz * 0.92) : bodyHz
            let primaryBusy = kickEnvelope >= 0.22 || rhythmEnvelope >= 0.20 || (now - lastPrimaryTransientTime) < 0.060

            // #15 Whisper-subtle Hi-Hat micro-tap strictly in quiet breaks (zero inter-beat grit)
            if !primaryBusy && rawStrength < 0.14 && fHiHat > 0.36 && (now - lastHiHatTickTime) > 0.075 {
                lastHiHatTickTime = now
                let hatHz = 194.0 + Double(fHiHat) * 16.0
                let hatLvl = min(0.10, fHiHat * 0.10 * safeIntensity * duckGain * velvetGain * thermalScale)
                let clean = Self.sanitizeActuation(tones: [(hz: hatHz, amp: 1.0)], durationMs: 5.5, level: hatLvl, allowVocalFormants: false)
                _lastOutputLevel = clean?.level ?? 0
                _lastFrequencyHz = clean != nil ? hatHz : 0
                os_unfair_lock_unlock(&lock)
                if let clean, fireHardware && (mock || ptr != nil) {
                    fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: now)
                }
                return clean
            }

            toneCount = 2
            if rhythmEnvelope > 0.16 && (subEnvelope > 0.16 || kickEnvelope > 0.14) {
                h1 = deepAnchorHz; a1 = Double(0.48 + max(kickEnvelope, subEnvelope) * 0.22)
                h2 = snareHz;      a2 = Double(0.44 + rhythmEnvelope * 0.26)
                displayHz = (rhythmEnvelope > kickEnvelope) ? snareHz : deepAnchorHz
                pulseDurationMs = max(14.5, 15.8 - densityShorten * 0.5)
            } else if rhythmEnvelope > 0.16 {
                h1 = snareHz;           a1 = 0.70
                h2 = max(66.0, bodyHz); a2 = 0.30
                displayHz = snareHz
                pulseDurationMs = max(13.8, 14.8 - densityShorten * 0.5)
            } else if kickEnvelope > 0.12 {
                h1 = deepAnchorHz; a1 = 0.70
                h2 = bodyHz;       a2 = 0.30
                displayHz = deepAnchorHz
                pulseDurationMs = max(15.8, 17.5 - tightnessShorten * 0.6)
            } else if fGuitar > 0.38 {
                h1 = 112.0; a1 = 0.64
                h2 = 150.0; a2 = 0.36
                displayHz = 126.0
                pulseDurationMs = 14.5
            } else if fPluck > 0.38 {
                h1 = 104.0; a1 = 0.68
                h2 = 132.0; a2 = 0.32
                displayHz = 112.0
                pulseDurationMs = 13.0
            } else {
                h1 = bodyHz; a1 = 0.74
                h2 = min(148.0, bodyHz * 1.55); a2 = 0.26
                displayHz = bodyHz
                pulseDurationMs = 16.8
                isSustainWave = true
            }

        case .cinema:
            // Strict < 78 Hz LFE isolation + < 0.03 pure speech calm + critically damped #34 IMAX Explosion
            let lfeWeight = cinemaLFEEnvelope * 0.94
            let impactWeight = cinemaImpactEnvelope * 1.02
            // #34 Rolling 62 Hz sub-tectonic shockwave strictly frames 2..10 (clean critical decay, zero mud)
            let shockwaveTail: Float = (cinemaStageFrame >= 2 && cinemaStageFrame <= 10 && cinemaStagePeak > 0.40)
                ? Float(11 - cinemaStageFrame) / 9.0 * cinemaStagePeak * 0.70
                : 0
            let combined = max(max(lfeWeight, impactWeight) * 0.86 + min(lfeWeight, impactWeight) * 0.26, shockwaveTail)
            rawStrength = combined > 0.065 ? min(1.0, powf(combined, 1.08)) : 0.0
            transientEnergy = cinemaImpactEnvelope

            let lfeHz = 60.0 + normalizedBassPitch * 22.0
            let crackHz = min(184.0, 156.0 + Double(cinemaImpactEnvelope) * 28.0)
            toneCount = 2
            if cinemaStageFrame <= 1 && cinemaStagePeak > 0.35 {
                // #34 Stage 1: instant supersonic crack
                h1 = crackHz; a1 = 0.72
                h2 = 76.0;    a2 = 0.28
                displayHz = crackHz
                pulseDurationMs = 13.5
            } else if shockwaveTail > 0.14 {
                // #34 Stage 2: rolling 62 Hz sub-tectonic wave (cleanly damped 18.0 ms)
                h1 = 62.0; a1 = 0.84
                h2 = 88.0; a2 = 0.16
                displayHz = 62.0
                pulseDurationMs = 18.0
                isSustainWave = true
            } else if cinemaImpactEnvelope > 0.16 && cinemaLFEEnvelope > 0.14 {
                h1 = lfeHz;   a1 = Double(0.56 + cinemaLFEEnvelope * 0.24)
                h2 = crackHz; a2 = Double(0.44 + cinemaImpactEnvelope * 0.30)
                displayHz = (cinemaImpactEnvelope > cinemaLFEEnvelope) ? crackHz : lfeHz
                pulseDurationMs = 17.0
            } else if cinemaImpactEnvelope > 0.14 {
                h1 = crackHz;          a1 = 0.76
                h2 = max(62.0, lfeHz); a2 = 0.24
                displayHz = crackHz
                pulseDurationMs = 14.0
            } else {
                h1 = lfeHz;                    a1 = 0.82
                h2 = min(124.0, lfeHz * 1.45); a2 = 0.18
                displayHz = lfeHz
                pulseDurationMs = 18.0
                isSustainWave = true
            }

        case .subtle:
            // V4-silky whisper-smooth single-tone pulse (<= 0.52 cap, crisp 16.8 ms — zero 21 ms beating buzz!)
            let gentlePulse = max(kickEnvelope * 0.72, max(subEnvelope * 0.56, max(fOrch * 0.36, fAmbient * 0.28))) + rhythmEnvelope * 0.22
            rawStrength = gentlePulse > 0.04 ? powf(min(1.0, gentlePulse), 1.18) : 0.0
            transientEnergy = min(0.35, max(kickEnvelope * 0.45, rhythmEnvelope * 0.30))
            let calmHz = min(132.0, 72.0 + normalizedBassPitch * 24.0 + Double(kickEnvelope) * 18.0 + lowResonanceLift * 0.45)
            toneCount = 1
            h1 = calmHz; a1 = 1.0
            displayHz = calmHz
            pulseDurationMs = 16.8
            isSustainWave = true

        case .lyrics, .fullSong:
            break
        }

        // #120 Build-Up Countdown pulse strictly in Rhythm+Bass during genuine silent riser build-ups
        if preset == .rhythmBass && rawStrength < 0.12 && fCountdown > 0.60 && fRiser > 0.55 && (now - lastCountdownTickTime) > 0.110 {
            lastCountdownTickTime = now
            let cHz = 124.0 + Double(fRiser) * 52.0
            let cLvl = min(0.22, fCountdown * 0.22 * safeIntensity * duckGain * velvetGain * thermalScale)
            let clean = Self.sanitizeActuation(tones: [(hz: cHz, amp: 0.78), (hz: 72.0, amp: 0.22)], durationMs: 8.5, level: cLvl, allowVocalFormants: false)
            _lastOutputLevel = clean?.level ?? 0
            _lastFrequencyHz = clean != nil ? cHz : 0
            os_unfair_lock_unlock(&lock)
            if let clean, fireHardware && (mock || ptr != nil) {
                fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: now)
            }
            return clean
        }

        let eq = Self.tapticResonanceEQ(forHz: h1)
        let finalLevel = applyPerceptualCurve(
            rawStrength: rawStrength,
            transientEnergy: transientEnergy,
            presetCap: preset.maxStrengthCap,
            userIntensity: safeIntensity,
            envelopeGain: duckGain * velvetGain * dynamicBoost * eq
        )

        if finalLevel < 0.03 {
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return nil
        }

        let rawTones: [(hz: Double, amp: Double)] = toneCount == 1
            ? [(hz: h1, amp: 1.0)]
            : [(hz: h1, amp: a1), (hz: h2, amp: a2)]
        let clean = Self.sanitizeActuation(
            tones: rawTones,
            durationMs: pulseDurationMs,
            level: finalLevel,
            allowVocalFormants: false
        )

        _lastOutputLevel = clean?.level ?? 0
        _lastFrequencyHz = clean != nil ? displayHz : 0
        os_unfair_lock_unlock(&lock)

        if let clean, fireHardware && (mock || ptr != nil) {
            fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: isSustainWave, now: now)
        }
        return clean
    }

    // MARK: - Ringtone Vibration Sync Synthesis

    func processRingtoneTick(frame: TactileFrame, userIntensity: Float, dt: Float = 0.010) {
        os_unfair_lock_lock(&musicTickLock)
        defer { os_unfair_lock_unlock(&musicTickLock) }
        let now = CACurrentMediaTime()
        let safeDt = vibeSafeDt(Double(dt))

        os_unfair_lock_lock(&lock)
        let ptr = motorPointer
        let mock = mockHardwareMode
        let activelyDucked = isActivelyDuckedLocked(now: now)
        _isDucked = activelyDucked
        vocalSnapshot.active = false

        if activelyDucked || frame.isSilent {
            ringtoneEnvelope *= vibeDecay(safeDt, tau: 0.026)
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            os_unfair_lock_unlock(&lock)
            return
        }

        let rEnergy = vibeSanitizeFloat(frame.ringtoneEnergy, min: 0, max: 1)
        let rOnset  = vibeSanitizeFloat(frame.ringtoneOnset, min: 0, max: 1)
        let target = rEnergy > 0.08 ? min(1.0, rEnergy + rOnset * 0.35) : 0.0
        ringtoneEnvelope += (target - ringtoneEnvelope) * vibeAlpha(safeDt, tau: target > ringtoneEnvelope ? 0.008 : 0.032)

        let effectiveIntensity = max(0.55, vibeSanitizeFloat(userIntensity, min: 0, max: 1))
        let finalLevel = applyPerceptualCurve(
            rawStrength: ringtoneEnvelope,
            transientEnergy: rOnset,
            presetCap: 0.86,
            userIntensity: effectiveIntensity,
            envelopeGain: 1.0
        )

        if finalLevel < 0.04 || (!mock && ptr == nil) {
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

        if let clean = Self.sanitizeActuation(
            tones: [(hz: ringHz, amp: 0.64), (hz: subBuzzHz, amp: 0.36)],
            durationMs: 13.0,
            level: finalLevel,
            allowVocalFormants: false
        ) {
            fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: now)
        }
    }

    // MARK: - Direct Safe Studio Actuation Helper & Live Actuator Self-Test

    /// Fires a sanitized `60–215 Hz`, `<= 0.90` tactile pulse for `Vibe Studio` previews.
    func playDirectTactilePulse(tones: [(hz: Double, amp: Double)], durationMs: Double, level: Float) {
        guard let clean = Self.sanitizeActuation(tones: tones, durationMs: durationMs, level: level, allowVocalFormants: false) else {
            return
        }
        os_unfair_lock_lock(&lock)
        let ptr = motorPointer
        let mock = mockHardwareMode
        _lastOutputLevel = clean.level
        _lastFrequencyHz = clean.tones[0].hz
        os_unfair_lock_unlock(&lock)
        guard mock || ptr != nil else { return }
        fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: CACurrentMediaTime())
    }

    /// Live Trackpad Health & Actuator Diagnostics snapshot (100% real hardware counters, zero idle work).
    func telemetryDiagnostics(now: CFTimeInterval = CACurrentMediaTime()) -> VibeEngineHealthTelemetry {
        os_unfair_lock_lock(&lock)
        let avail = mockHardwareMode || motorPointer != nil
        let builtIn = isBuiltInTrackpad
        let devID = motorDeviceID
        let hz = _lastFrequencyHz
        let lvl = _lastOutputLevel
        let ducked = _isDucked
        let thermal = thermalCritical
        os_unfair_lock_unlock(&lock)

        os_unfair_lock_lock(&telemetryLock)
        let pulses = sessionPulseCount
        let errors = totalPlayErrorCount
        let elided = totalElidedSustainCount
        let duckSkips = totalDuckSkippedCount
        let lastT = lastPulseWallTime
        let avgInt = avgFrameIntervalMs
        let jitter = frameJitterMs
        let rawDuty = dutyCycleEMA
        let lastCompute = lastActuateComputeMs

        // Compute real measured cadence (Hz) from recent pulses within the last 0.30 s window
        var recentCount = 0
        var oldestRecent: CFTimeInterval = .greatestFiniteMagnitude
        var newestRecent: CFTimeInterval = 0
        let count = min(pulseTimestampFilled, pulseTimestamps.count)
        for i in 0..<count {
            let ts = pulseTimestamps[i]
            if ts > 0 && (now - ts) >= 0 && (now - ts) <= 0.30 {
                recentCount += 1
                if ts < oldestRecent { oldestRecent = ts }
                if ts > newestRecent { newestRecent = ts }
            }
        }
        os_unfair_lock_unlock(&telemetryLock)

        let cadenceHz: Double
        if recentCount >= 2 {
            let span = max(0.02, newestRecent - oldestRecent)
            cadenceHz = min(350.0, Double(recentCount - 1) / span)
        } else {
            cadenceHz = 0.0
        }

        let idleAge = lastT > 0 ? max(0, now - lastT) : 10.0
        let liveDuty: Float = idleAge > 0.45 ? 0.0 : vibeSanitizeFloat(rawDuty * 100.0 * Float(max(0.0, 1.0 - max(0.0, idleAge - 0.12) / 0.33)), min: 0, max: 100)
        let jitterPenalty: Double = avgInt > 0.5 ? min(45.0, (jitter / max(4.0, avgInt)) * 100.0) : 0.0
        let errPenalty: Double = pulses > 0 ? min(40.0, (Double(errors) / Double(pulses)) * 100.0) : 0.0
        let consistency = vibeSanitizeFloat(Float(100.0 - jitterPenalty - errPenalty), min: 0, max: 100, fallback: 100)

        return VibeEngineHealthTelemetry(
            isAvailable: avail,
            isBuiltInTrackpad: builtIn,
            motorDeviceID: devID,
            sessionPulseCount: pulses,
            droppedFrameCount: errors &+ duckSkips,
            playErrorCount: errors,
            elidedSustainCount: elided,
            consistencyPercent: consistency,
            dutyCyclePercent: liveDuty,
            measuredCadenceHz: cadenceHz,
            lastActuateComputeMs: idleAge > 1.0 ? 0.0 : lastCompute,
            avgFrameIntervalMs: avgInt,
            frameJitterMs: jitter,
            liveHz: idleAge > 0.35 ? 0.0 : hz,
            liveLevel: idleAge > 0.35 ? 0.0 : lvl,
            isDucked: ducked,
            thermalCritical: thermal
        )
    }

    /// 1-Tap calibrated Low -> Medium -> High Force Touch Actuator Self-Test (non-blocking, zero usleep).
    /// Strictly respects all hardware safety bounds (60...215 Hz, <= 0.90, 3...40 ms).
    func runActuatorSelfTest(
        onStage: @escaping @Sendable (ActuatorSelfTestStage) -> Void,
        onStepFired: (@Sendable (_ label: String, _ hz: Double, _ level: Float, _ latencyMs: Double) -> Void)? = nil
    ) {
        if !isAvailable { _ = openMotor() }
        guard isAvailable else {
            onStage(.completed(passed: false, avgLatencyMs: 0, detail: "Force Touch unavailable"))
            return
        }

        let steps: [(delayMs: Int, label: String, progress: Float, tones: [(hz: Double, amp: Double)], durationMs: Double, level: Float)] = [
            (0,   "LOW · 72 Hz",  0.33, [(72.0,  0.78), (108.0, 0.22)], 18.0, 0.30),
            (210, "MED · 128 Hz", 0.66, [(128.0, 0.74), (74.0,  0.26)], 15.0, 0.58),
            (420, "HIGH · 186 Hz", 1.0, [(186.0, 0.72), (72.0,  0.28)], 14.0, 0.84)
        ]

        macHapticQueue.async { [weak self] in
            guard let self else { return }
            self.selfTestGen &+= 1
            let gen = self.selfTestGen

            os_unfair_lock_lock(&self.telemetryLock)
            let errorsBefore = self.totalPlayErrorCount
            os_unfair_lock_unlock(&self.telemetryLock)

            final class SweepAccum: @unchecked Sendable {
                var lock = os_unfair_lock()
                var totalLatencyMs: Double = 0
                var firedCount: Int = 0
            }
            let accum = SweepAccum()

            for step in steps {
                let fireStep: @Sendable () -> Void = { [weak self] in
                    guard let self, self.selfTestGen == gen else { return }
                    onStage(.running(stepLabel: step.label, progress: step.progress))
                    guard let clean = Self.sanitizeActuation(
                        tones: step.tones,
                        durationMs: step.durationMs,
                        level: step.level,
                        allowVocalFormants: false
                    ) else { return }

                    os_unfair_lock_lock(&self.lock)
                    let ptr = self.motorPointer
                    let mock = self.mockHardwareMode
                    self._lastOutputLevel = clean.level
                    self._lastFrequencyHz = clean.tones[0].hz
                    os_unfair_lock_unlock(&self.lock)

                    guard mock || ptr != nil else { return }
                    let t0 = CACurrentMediaTime()
                    self.fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: t0)
                    let stepMs = max(0, (CACurrentMediaTime() - t0) * 1000.0)

                    os_unfair_lock_lock(&accum.lock)
                    accum.totalLatencyMs += stepMs
                    accum.firedCount += 1
                    os_unfair_lock_unlock(&accum.lock)

                    onStepFired?(step.label, clean.tones[0].hz, clean.level, stepMs)
                }

                if step.delayMs == 0 {
                    fireStep()
                } else {
                    self.macHapticQueue.asyncAfter(deadline: .now() + .milliseconds(step.delayMs), execute: fireStep)
                }
            }

            self.macHapticQueue.asyncAfter(deadline: .now() + .milliseconds(610)) { [weak self] in
                guard let self, self.selfTestGen == gen else { return }
                os_unfair_lock_lock(&self.telemetryLock)
                let errorsAfter = self.totalPlayErrorCount
                os_unfair_lock_unlock(&self.telemetryLock)

                os_unfair_lock_lock(&accum.lock)
                let fired = accum.firedCount
                let avgMs = fired > 0 ? (accum.totalLatencyMs / Double(fired)) : 0
                os_unfair_lock_unlock(&accum.lock)

                let deltaErr = errorsAfter &- errorsBefore
                let passed = self.isAvailable && fired == steps.count && deltaErr == 0
                let detail = passed
                    ? "3/3 crisp · 0 err"
                    : (deltaErr > 0 ? "\(deltaErr) actuator err" : "Incomplete sweep")
                onStage(.completed(passed: passed, avgLatencyMs: avgMs, detail: detail))
            }
        }
    }

    // MARK: - Non-Blocking Micro-Confirmations & All 18 MacHapticKind Waveforms (VE-5 & #118 Zero usleep)

    func actuateIfOpen(
        tones: [(hz: Double, amp: Double)],
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool = false
    ) {
        guard let clean = Self.sanitizeActuation(tones: tones, durationMs: durationMs, level: level, allowVocalFormants: allowVocalFormants) else {
            return
        }
        os_unfair_lock_lock(&lock)
        let ptr = motorPointer
        let mock = mockHardwareMode
        os_unfair_lock_unlock(&lock)
        guard mock || ptr != nil else { return }
        fireSanitized(clean, ptr: ptr, allowVocalFormants: allowVocalFormants, isSustain: false, now: CACurrentMediaTime())
    }

    private func scheduleHapticSequence(_ steps: [(delayMs: Int, tones: [(hz: Double, amp: Double)], durationMs: Double, level: Float, vocal: Bool)], coalesce: Bool = true) {
        macHapticQueue.async { [weak self] in
            guard let self else { return }
            let seq: UInt64
            if coalesce {
                self.macHapticSeq &+= 1
                seq = self.macHapticSeq
            } else {
                seq = 0
            }
            for step in steps {
                if step.delayMs <= 0 {
                    self.actuateIfOpen(tones: step.tones, durationMs: step.durationMs, level: step.level, allowVocalFormants: step.vocal)
                } else {
                    self.macHapticQueue.asyncAfter(deadline: .now() + .milliseconds(step.delayMs)) { [weak self] in
                        guard let self else { return }
                        if coalesce && self.macHapticSeq != seq { return }
                        self.actuateIfOpen(tones: step.tones, durationMs: step.durationMs, level: step.level, allowVocalFormants: step.vocal)
                    }
                }
            }
        }
    }

    func playWelcomeFeelSample(intensity: Float) {
        if !isAvailable { _ = openMotor() }
        guard isAvailable else { return }
        let u = vibeSanitizeFloat(intensity, min: 0.35, max: 1.0, fallback: 0.72)
        let s: Float = 0.46 + 0.54 * powf(u, 0.65)
        scheduleHapticSequence([
            (0,   [(68, 0.76), (112, 0.24)], 24, 0.70 * s, false),
            (105, [(168, 0.68), (86, 0.32)], 13, 0.58 * s, false),
            (200, [(76, 0.55), (136, 0.45)], 28, 0.76 * s, false)
        ])
    }

    func playQuickSkipTick() {
        guard isAvailable else { return }
        scheduleHapticSequence([(0, [(164, 0.78), (88, 0.22)], 10, 0.36, false)])
    }

    func playUpdaterConfirmation(foundUpdate: Bool) {
        guard isAvailable else { return }
        if foundUpdate {
            scheduleHapticSequence([
                (0,  [(136, 0.75), (78, 0.25)], 12, 0.42, false),
                (48, [(184, 0.78), (96, 0.22)], 14, 0.50, false)
            ])
        } else {
            scheduleHapticSequence([(0, [(154, 0.76), (84, 0.24)], 11, 0.36, false)])
        }
    }

    func playMicroConfirmation(preset: FeelPreset, intensity: Float, turningOff: Bool = false) {
        guard isAvailable else { return }
        let u = vibeSanitizeFloat(intensity, min: 0.0, max: 1.0)
        let s: Float = u <= 0.005 ? 0.30 : (0.34 + 0.48 * powf(u, 0.65))
        if turningOff {
            scheduleHapticSequence([(0, [(70, 1.0)], 14, 0.28 * s, false)])
            return
        }
        switch preset {
        case .bassOnly:
            scheduleHapticSequence([(0, [(72, 0.76), (110, 0.24)], 24, 0.68 * s, false)])
        case .rhythmBass:
            scheduleHapticSequence([
                (0,  [(68, 0.70), (120, 0.30)], 22, 0.68 * s, false),
                (58, [(76, 0.45), (186, 0.55)], 15, 0.54 * s, false)
            ])
        case .cinema:
            scheduleHapticSequence([
                (0,  [(64, 0.74), (138, 0.26)], 28, 0.72 * s, false),
                (48, [(62, 0.82), (96, 0.18)],  22, 0.50 * s, false)
            ])
        case .lyrics:
            var steps: [(Int, [(hz: Double, amp: Double)], Double, Float, Bool)] = []
            for step in 0..<6 {
                let frac = Double(step) / 5.0
                steps.append((step * 8, [(165.0, 0.18), (420.0 + frac * 280.0, 0.38), (920.0 + frac * 540.0, 0.44)], 8.2, min(0.42, 0.38 * s), true))
            }
            scheduleHapticSequence(steps)
        case .fullSong:
            scheduleHapticSequence([(0, [(72, 0.50), (520, 0.24), (1420, 0.26)], 20, 0.56 * s, true)])
        case .subtle:
            scheduleHapticSequence([(0, [(96, 1.0)], 16, 0.34 * s, false)])
        }
    }

    /// #85 Eyes-Free 4-Finger Tap Signatures: distinct rising/falling two-tone click per step (1..4).
    func playFourFingerConfirmation(step: Int = 1, turningOn: Bool, intensity: Float) {
        guard isAvailable else { return }
        let s = max(0.32, min(0.72, 0.32 + 0.42 * powf(vibeSanitizeFloat(intensity, min: 0, max: 1), 0.65)))
        switch step {
        case 1: // Haptics ON: crisp rising double-tap
            scheduleHapticSequence([
                (0,  [(118, 0.80), (72, 0.20)], 11, 0.42 * s, false),
                (38, [(164, 0.80), (86, 0.20)], 12, 0.48 * s, false)
            ])
        case 2: // Light ON: airy high rising twin-chime + subtle 120 ms keyboard wink via VibeLink
            scheduleHapticSequence([
                (0,  [(148, 0.82), (82, 0.18)], 10, 0.42 * s, false),
                (36, [(194, 0.84), (96, 0.16)], 11, 0.48 * s, false)
            ])
            vibeLink?.triggerInteractiveLightPulse(intensity: 0.55, decayMs: 120)
        case 3: // Haptics OFF: soft falling double-tap
            scheduleHapticSequence([
                (0,  [(140, 0.78), (78, 0.22)], 11, 0.38 * s, false),
                (40, [(84,  0.82), (62, 0.18)], 14, 0.34 * s, false)
            ])
        case 4: // Light OFF: gentle low descending settle + soft keyboard wink
            scheduleHapticSequence([
                (0,  [(124, 0.80), (74, 0.20)], 11, 0.34 * s, false),
                (42, [(72,  0.86), (60, 0.14)], 15, 0.30 * s, false)
            ])
            vibeLink?.triggerInteractiveLightPulse(intensity: 0.28, decayMs: 120)
        default:
            let hz: Double = turningOn ? 128.0 : 82.0
            scheduleHapticSequence([(0, [(hz, 1.0)], 15, 0.42 * s, false)])
        }
    }

    func playDrawConfirmation(enabled: Bool, intensity: Float, texture: DrawTexture) {
        guard isAvailable else { return }
        let s = max(0.30, min(0.75, 0.32 + 0.46 * powf(vibeSanitizeFloat(intensity, min: 0, max: 1), 0.65)))
        if !enabled {
            scheduleHapticSequence([(0, [(86, 1.0)], 14, 0.30 * s, false)])
            return
        }
        switch texture {
        case .regular:
            scheduleHapticSequence([
                (0,  [(138, 1.0)], 12, 0.38 * s, false),
                (36, [(178, 1.0)], 12, 0.44 * s, false)
            ])
        case .microClicks:
            scheduleHapticSequence([
                (0,  [(188, 0.8), (96, 0.2)], 9, 0.56 * s, false),
                (36, [(188, 0.8), (96, 0.2)], 9, 0.56 * s, false),
                (72, [(188, 0.8), (96, 0.2)], 9, 0.56 * s, false)
            ])
        case .elastic:
            scheduleHapticSequence([
                (0,  [(112, 0.78), (66, 0.22)], 10, 0.42 * s, false),
                (34, [(178, 0.78), (94, 0.22)],  9, 0.54 * s, false),
                (62, [(72,  0.78), (110, 0.22)], 18, 0.62 * s, false)
            ])
        case .drumPads:
            scheduleHapticSequence([
                (0,  [(70,  0.78), (110, 0.22)], 18, 0.62 * s, false),
                (52, [(178, 0.68), (92,  0.32)], 13, 0.54 * s, false)
            ])
        case .ripple:
            scheduleHapticSequence([
                (0,  [(156, 0.76), (82, 0.24)], 11, 0.52 * s, false),
                (44, [(118, 0.76), (68, 0.24)], 12, 0.36 * s, false),
                (86, [(88,  0.80), (62, 0.20)], 13, 0.22 * s, false)
            ])
        }
    }

    func playAppFocusConfirmation(enabled: Bool, intensity: Float) {
        guard isAvailable else { return }
        let s = max(0.30, min(0.68, 0.32 + 0.42 * powf(vibeSanitizeFloat(intensity, min: 0, max: 1), 0.65)))
        if enabled {
            scheduleHapticSequence([(0, [(164, 0.78), (92, 0.22)], 11, 0.44 * s, false)])
        } else {
            scheduleHapticSequence([(0, [(96, 1.0)], 12, 0.32 * s, false)])
        }
    }

    /// Plays any of the 18 MacHapticKind waveforms serialized on `macHapticQueue` (VE-5, zero usleep #118).
    func playMacHaptic(_ kind: MacHapticKind, intensity macHapticsIntensity: Float) {
        let u = vibeSanitizeFloat(macHapticsIntensity, min: 0.0, max: 1.0)
        guard u > 0.005 else { return }

        if case .sliderDetent = kind {
            let now = CACurrentMediaTime()
            os_unfair_lock_lock(&lock)
            let tooSoon = (now - lastSliderDetentTime) < 0.035
            if !tooSoon { lastSliderDetentTime = now }
            os_unfair_lock_unlock(&lock)
            if tooSoon { return }
        }

        if !isAvailable { _ = openMotor() }
        guard isAvailable else { return }

        let scale: Float = max(0.18, min(1.0, 0.22 + 0.78 * powf(u, 0.62)))
        let pulseCallback = onMacHapticPulse

        var reportedHz: Double = 148.0
        var reportedLevel: Float = 0.0
        var steps: [(Int, [(hz: Double, amp: Double)], Double, Float, Bool)] = []

        switch kind {
        case .spaceSwipe:
            reportedHz = 124.0; reportedLevel = min(0.86, 0.80 * scale)
            steps = [(0, [(84, 0.62), (164, 0.38)], 18, reportedLevel, false)]

        case .scrollDetent(let velocity):
            // #115 Knurled Steel Watch Crown detent (4.5 ms crisp brass-steel tick + 78 Hz housing weight)
            let v = vibeSanitizeFloat(velocity, min: 0, max: 1)
            reportedHz = 150.0 + Double(v) * 28.0
            reportedLevel = min(0.62, (0.34 + v * 0.22) * scale)
            steps = [(0, [(reportedHz, 0.78), (78.0, 0.22)], 4.5, reportedLevel, false)]

        case .screenEdgeBump(let velocity):
            // #117 Elastic Rubber Screen-Edge Bumper (74 Hz body + 108 Hz rubber rebound, 14 ms)
            let v = vibeSanitizeFloat(velocity, min: 0, max: 1)
            reportedHz = 74.0 + Double(v) * 14.0
            reportedLevel = min(0.76, (0.42 + v * 0.32) * scale)
            steps = [(0, [(reportedHz, 0.68), (108.0 + Double(v) * 14.0, 0.32)], 14.0, reportedLevel, false)]

        case .volumeStep(let up, let lvl):
            let c = Double(vibeSanitizeFloat(lvl, min: 0, max: 1))
            let hz = 124.0 + c * 72.0 + (up ? 8.0 : -6.0)
            reportedHz = hz; reportedLevel = min(0.84, 0.74 * scale)
            steps.append((0, [(hz, 0.76), (max(66.0, hz * 0.52), 0.24)], 13.5, reportedLevel, false))
            if c <= 0.01 || c >= 0.99 {
                steps.append((28, [(74.0, 0.80), (120.0, 0.20)], 16.0, min(0.86, reportedLevel * 1.06), false))
            }

        case .brightnessStep(let up, let lvl):
            let c = Double(vibeSanitizeFloat(lvl, min: 0, max: 1))
            let hz = 130.0 + c * 68.0 + (up ? 6.0 : -6.0)
            reportedHz = hz; reportedLevel = min(0.82, 0.70 * scale)
            steps.append((0, [(hz, 0.78), (max(68.0, hz * 0.52), 0.22)], 13.0, reportedLevel, false))
            if c <= 0.01 || c >= 0.99 {
                steps.append((28, [(76.0, 0.80), (122.0, 0.20)], 15.0, min(0.84, reportedLevel * 1.06), false))
            }

        case .muteToggle(let muted):
            if muted {
                reportedHz = 72.0; reportedLevel = min(0.86, 0.78 * scale)
                steps = [(0, [(72.0, 0.78), (118.0, 0.22)], 20.0, reportedLevel, false)]
            } else {
                reportedHz = 186.0; reportedLevel = min(0.84, 0.74 * scale)
                steps = [
                    (0,  [(146.0, 0.78), (84.0, 0.22)], 12.0, min(0.82, 0.68 * scale), false),
                    (30, [(186.0, 0.80), (96.0, 0.20)], 12.0, reportedLevel, false)
                ]
            }

        case .appSwitch:
            reportedHz = 162.0; reportedLevel = min(0.76, 0.62 * scale)
            steps = [(0, [(162.0, 0.74), (86.0, 0.26)], 12.0, reportedLevel, false)]

        case .sliderPreview:
            reportedHz = 152.0; reportedLevel = min(0.84, 0.74 * scale)
            steps = [(0, [(152.0, 0.76), (84.0, 0.24)], 13.0, reportedLevel, false)]

        case .sliderDetent(let atEndStop):
            // #48 Machined-Knob Slider Detents: micro-notch at 25/50/75%, firm end-stop at 0/100%
            reportedHz = atEndStop ? 112.0 : 184.0
            reportedLevel = min(0.68, (atEndStop ? 0.56 : 0.34) * scale)
            steps = [(0, [(reportedHz, 0.80), (atEndStop ? 68.0 : 94.0, 0.20)], atEndStop ? 12.0 : 6.0, reportedLevel, false)]

        case .powerAdapterChanged(let pluggedIn):
            reportedHz = pluggedIn ? 156.0 : 88.0; reportedLevel = min(0.84, 0.74 * scale)
            if pluggedIn {
                steps = [
                    (0,  [(92.0,  0.76), (64.0, 0.24)], 15.0, min(0.76, 0.60 * scale), false),
                    (52, [(156.0, 0.76), (86.0, 0.24)], 14.0, reportedLevel, false)
                ]
            } else {
                steps = [
                    (0,  [(140.0, 0.78), (82.0, 0.22)], 12.0, min(0.72, 0.56 * scale), false),
                    (46, [(84.0,  0.80), (62.0, 0.20)], 16.0, reportedLevel, false)
                ]
            }

        case .lowBatteryWarning(let percent):
            // #87 Gentle double heartbeat at 20% and 10%
            let urgent = percent <= 10
            reportedHz = 72.0; reportedLevel = min(0.74, (urgent ? 0.64 : 0.48) * scale)
            steps = [
                (0,   [(72.0, 0.82), (108.0, 0.18)], 18.0, reportedLevel, false),
                (140, [(68.0, 0.84), (102.0, 0.16)], 20.0, reportedLevel * 0.90, false)
            ]

        case .trackChanged:
            reportedHz = 168.0; reportedLevel = min(0.74, 0.58 * scale)
            steps = [(0, [(168.0, 0.78), (92.0, 0.22)], 10.5, reportedLevel, false)]

        case .playPauseToggled(let playing):
            reportedHz = playing ? 158.0 : 92.0; reportedLevel = min(0.74, 0.58 * scale)
            steps = [(0, [(reportedHz, 0.76), (playing ? 86.0 : 64.0, 0.24)], playing ? 11.0 : 14.0, reportedLevel, false)]

        case .audioRouteConnected:
            reportedHz = 176.0; reportedLevel = min(0.78, 0.66 * scale)
            steps = [
                (0,  [(134.0, 0.78), (78.0, 0.22)], 11.0, reportedLevel * 0.84, false),
                (44, [(176.0, 0.78), (92.0, 0.22)], 12.0, reportedLevel, false)
            ]

        case .displayTopologyChanged:
            reportedHz = 114.0; reportedLevel = min(0.78, 0.68 * scale)
            steps = [(0, [(76.0, 0.65), (144.0, 0.35)], 18.0, reportedLevel, false)]

        case .volumeMounted(let mounted):
            reportedHz = mounted ? 148.0 : 96.0; reportedLevel = min(0.74, 0.60 * scale)
            steps = [(0, [(reportedHz, 0.76), (mounted ? 84.0 : 66.0, 0.24)], 13.0, reportedLevel, false)]

        case .themeAppearanceFlipped:
            reportedHz = 142.0; reportedLevel = min(0.72, 0.54 * scale)
            steps = [(0, [(142.0, 0.76), (80.0, 0.24)], 11.5, reportedLevel, false)]

        case .wakeGreeting:
            // #61 Soft 72 Hz heartbeat after > 5 min sleep
            reportedHz = 72.0; reportedLevel = min(0.36, 0.28 * scale)
            steps = [(0, [(72.0, 0.84), (108.0, 0.16)], 18.0, reportedLevel, false)]
        }

        scheduleHapticSequence(steps, coalesce: true)
        if kind.showsInBadgePill {
            let meterNorm = min(1.0, reportedLevel / 0.86)
            pulseCallback?(meterNorm, reportedHz, kind.shortBadge)
        }
    }

    // MARK: - Low-Level Direct-CF Reusable-Template Actuation (Section 3.0.B #1 + VE-2 + #107)

    func fireSanitized(
        _ clean: SanitizedActuation,
        ptr: UnsafeMutableRawPointer?,
        allowVocalFormants: Bool,
        isSustain: Bool,
        now: CFTimeInterval
    ) {
        // Reusable CF templates already eliminate per-tick dict/array allocations with zero dropped frames;
        // only guard against duplicate sub-millisecond double-fires (< 5 ms) so 100 Hz 808s stay 100% continuous.
        if isSustain && clean.tones.count <= 2 {
            let h = clean.tones[0].hz
            os_unfair_lock_lock(&mainCFLock)
            let tooClose = (now - lastSustainFireTime) < 0.005 &&
                abs(h - lastSustainHz) < 0.5 &&
                abs(clean.level - lastSustainLevel) < 0.004
            if !tooClose {
                lastSustainFireTime = now
                lastSustainHz = h
                lastSustainLevel = clean.level
            }
            os_unfair_lock_unlock(&mainCFLock)
            if tooClose {
                os_unfair_lock_lock(&telemetryLock)
                totalElidedSustainCount &+= 1
                os_unfair_lock_unlock(&telemetryLock)
                return
            }
        }

        vibeLink?.recordTapticActuation(at: now, level: clean.level) // #107 self-echo blanking

        if mockHardwareMode {
            let t0 = CACurrentMediaTime()
            onMockActuation?(clean)
            let computeMs = max(0, (CACurrentMediaTime() - t0) * 1000.0)
            recordActuationTelemetry(now: now, durationMs: clean.durationMs, level: clean.level, computeMs: computeMs, hadError: false)
            return
        }
        guard let ptr else { return }

        let t0 = CACurrentMediaTime()
        os_unfair_lock_lock(&mainCFLock)
        let dict: CFDictionary
        switch clean.tones.count {
        case 1:
            dict = mainCFTemplates.prepare1(h1: clean.tones[0].hz, durationMs: clean.durationMs)
        case 2:
            dict = mainCFTemplates.prepare2(
                h1: clean.tones[0].hz, a1: clean.tones[0].amp,
                h2: clean.tones[1].hz, a2: clean.tones[1].amp,
                durationMs: clean.durationMs
            )
        default:
            dict = mainCFTemplates.prepare3(
                h1: clean.tones[0].hz, a1: clean.tones[0].amp,
                h2: clean.tones[1].hz, a2: clean.tones[1].amp,
                h3: clean.tones[2].hz, a3: clean.tones[2].amp,
                durationMs: clean.durationMs
            )
        }
        let hadError = playCFDict(dict, ptr: ptr, safeLevel: clean.level, now: now)
        os_unfair_lock_unlock(&mainCFLock)
        let computeMs = max(0, (CACurrentMediaTime() - t0) * 1000.0)
        recordActuationTelemetry(now: now, durationMs: clean.durationMs, level: clean.level, computeMs: computeMs, hadError: hadError)
    }

    private func actuate2Direct(
        ptr: UnsafeMutableRawPointer?,
        templates: ReusableCFTemplateSet,
        h1: Double, a1: Double,
        h2: Double, a2: Double,
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        guard let clean = Self.sanitizeActuation(
            tones: [(h1, a1), (h2, a2)],
            durationMs: durationMs,
            level: level,
            allowVocalFormants: allowVocalFormants
        ) else { return }
        let now = CACurrentMediaTime()
        vibeLink?.recordTapticActuation(at: now, level: clean.level)
        if mockHardwareMode {
            let t0 = CACurrentMediaTime()
            onMockActuation?(clean)
            recordActuationTelemetry(now: now, durationMs: clean.durationMs, level: clean.level, computeMs: max(0, (CACurrentMediaTime() - t0) * 1000.0), hadError: false)
            return
        }
        guard let ptr else { return }
        let t0 = CACurrentMediaTime()
        let dict = templates.prepare2(
            h1: clean.tones[0].hz, a1: clean.tones[0].amp,
            h2: clean.tones[1].hz, a2: clean.tones[1].amp,
            durationMs: clean.durationMs
        )
        let hadError = playCFDict(dict, ptr: ptr, safeLevel: clean.level, now: now)
        recordActuationTelemetry(now: now, durationMs: clean.durationMs, level: clean.level, computeMs: max(0, (CACurrentMediaTime() - t0) * 1000.0), hadError: hadError)
    }

    private func actuate3Direct(
        ptr: UnsafeMutableRawPointer?,
        templates: ReusableCFTemplateSet,
        h1: Double, a1: Double,
        h2: Double, a2: Double,
        h3: Double, a3: Double,
        durationMs: Double,
        level: Float,
        allowVocalFormants: Bool
    ) {
        guard let clean = Self.sanitizeActuation(
            tones: [(h1, a1), (h2, a2), (h3, a3)],
            durationMs: durationMs,
            level: level,
            allowVocalFormants: allowVocalFormants
        ) else { return }
        let now = CACurrentMediaTime()
        vibeLink?.recordTapticActuation(at: now, level: clean.level)
        if mockHardwareMode {
            let t0 = CACurrentMediaTime()
            onMockActuation?(clean)
            recordActuationTelemetry(now: now, durationMs: clean.durationMs, level: clean.level, computeMs: max(0, (CACurrentMediaTime() - t0) * 1000.0), hadError: false)
            return
        }
        guard let ptr else { return }
        let t0 = CACurrentMediaTime()
        let dict = templates.prepare3(
            h1: clean.tones[0].hz, a1: clean.tones[0].amp,
            h2: clean.tones[1].hz, a2: clean.tones[1].amp,
            h3: clean.tones[2].hz, a3: clean.tones[2].amp,
            durationMs: clean.durationMs
        )
        let hadError = playCFDict(dict, ptr: ptr, safeLevel: clean.level, now: now)
        recordActuationTelemetry(now: now, durationMs: clean.durationMs, level: clean.level, computeMs: max(0, (CACurrentMediaTime() - t0) * 1000.0), hadError: hadError)
    }

    @inline(__always)
    private func recordActuationTelemetry(
        now: CFTimeInterval,
        durationMs: Double,
        level: Float,
        computeMs: Double,
        hadError: Bool
    ) {
        os_unfair_lock_lock(&telemetryLock)
        sessionPulseCount &+= 1
        if hadError { totalPlayErrorCount &+= 1 }
        lastActuateComputeMs = computeMs.isFinite ? max(0, computeMs) : 0

        if lastPulseWallTime > 0 {
            let dtMs = (now - lastPulseWallTime) * 1000.0
            // Track cadence & jitter strictly during continuous pulse streams (2...40 ms spacing)
            if dtMs >= 2.0 && dtMs <= 40.0 {
                if avgFrameIntervalMs <= 0 {
                    avgFrameIntervalMs = dtMs
                    frameJitterMs = 0
                } else {
                    let dev = abs(dtMs - avgFrameIntervalMs)
                    avgFrameIntervalMs = avgFrameIntervalMs * 0.88 + dtMs * 0.12
                    frameJitterMs = frameJitterMs * 0.88 + dev * 0.12
                }
            }
            let effectiveSpacingMs = max(8.0, min(120.0, dtMs > 0 ? dtMs : 12.0))
            let instDuty = min(1.0, Float(durationMs / effectiveSpacingMs)) * min(1.0, level / kVibeHardMaxLevel)
            dutyCycleEMA = dutyCycleEMA * 0.85 + instDuty * 0.15
        } else {
            dutyCycleEMA = min(1.0, Float(durationMs / 25.0)) * min(1.0, level / kVibeHardMaxLevel) * 0.35
        }
        lastPulseWallTime = now

        pulseTimestamps[pulseTimestampCursor] = now
        pulseTimestampCursor = (pulseTimestampCursor + 1) % pulseTimestamps.count
        if pulseTimestampFilled < pulseTimestamps.count { pulseTimestampFilled += 1 }
        os_unfair_lock_unlock(&telemetryLock)
    }

    @inline(__always)
    @discardableResult
    private func playCFDict(_ shapeDict: CFDictionary, ptr: UnsafeMutableRawPointer, safeLevel: Float, now: CFTimeInterval) -> Bool {
        guard let mtActuationCreate, let mtActuationPlay else { return true }
        guard let actuation = mtActuationCreate(shapeDict, 0) else { return true }
        let status = mtActuationPlay(actuation, ptr, 0, safeLevel, 0)
        Unmanaged<AnyObject>.fromOpaque(actuation).release()

        // VE-2: detect dead motorPointer after sleep/disconnect and trigger safe reopen recovery
        if status != 0 {
            os_unfair_lock_lock(&lock)
            consecutivePlayErrors += 1
            let shouldReopen = consecutivePlayErrors >= 3 && (now - lastReopenAttemptTime) > 1.0
            if shouldReopen { lastReopenAttemptTime = now; consecutivePlayErrors = 0 }
            os_unfair_lock_unlock(&lock)
            if shouldReopen {
                macHapticQueue.async { [weak self] in
                    _ = self?.openMotor(forceReopen: true)
                }
            }
            return true
        } else if consecutivePlayErrors != 0 {
            os_unfair_lock_lock(&lock)
            consecutivePlayErrors = 0
            os_unfair_lock_unlock(&lock)
        }
        return false
    }
}
