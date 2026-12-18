// VibeLink.swift
// VibePAD V5 — Unified Synchronization, Delay Alignment & Transition Coordinator
//
// Coordinates VibeEngine (Trackpad) and VibeLightEngine (Keyboard Backlight) onto one shared clock:
//   - DelayCompensator: 64-slot zero-allocation ring buffer compensating CoreAudio HAL latency +
//     calibrated 130 ms Bluetooth/AirPods wireless baseline + per-device UID offset (-50...+100 ms),
//     automatically bypassed (0 ms) in Live Mic and Ringtone Sync.
//   - Unified 400 ms Velvet Fade-In out of silence (>= 0.45 s) applied identically to both engines.
//   - Pre-Drop Breath -> Drop-Bloom phase lock & #75 predictive sub-tick downbeat alignment.
//   - #101 Track-Skip / Scrub / Automix Crossfade handshake (80 ms fast-AGC + 45 ms de-click).
//   - #107 Taptic-to-Mic chassis self-echo blanking window (~22 ms).
//   - #105 Interactive pulse hook (Draw 2.0 / 4-Finger Tap -> VibeLightEngine).

import CoreAudio
import Foundation

// MARK: - Bluetooth / HAL Delay Compensator (64-Slot Ring Buffer)

struct DelayCompensator: Sendable {
    static let capacity = 64 // 640 ms at 100 Hz
    static let calibratedBluetoothBaselineMs = 130

    private var ring: [TactileFrame]
    private var writeIndex = 0
    private var filledCount = 0

    var ringOccupancy: Int { filledCount }

    private(set) var halLatencyMs: Int = 0
    private(set) var isBluetoothOutput: Bool = false
    private(set) var deviceUID: String = "default"
    private(set) var userOffsetMs: Int = 0

    init() {
        self.ring = [TactileFrame](repeating: TactileFrame(), count: Self.capacity)
    }

    mutating func resetBuffer() {
        writeIndex = 0
        filledCount = 0
    }

    /// Updates hardware latency metadata (typically on CoreAudio default-output change).
    mutating func configureRoute(
        deviceUID: String,
        isBluetooth: Bool,
        halLatencyMs: Int,
        userOffsetMs: Int
    ) {
        self.deviceUID = deviceUID.isEmpty ? "default" : deviceUID
        self.isBluetoothOutput = isBluetooth
        self.halLatencyMs = max(0, min(400, halLatencyMs))
        self.userOffsetMs = max(-50, min(100, userOffsetMs))
    }

    mutating func setUserOffsetMs(_ offsetMs: Int) {
        self.userOffsetMs = max(-50, min(100, offsetMs))
    }

    /// Effective sync delay in milliseconds (`0` when bypassed for Live Mic or Ringtone Sync).
    func effectiveDelayMs(bypass: Bool) -> Int {
        guard !bypass else { return 0 }
        let base = isBluetoothOutput ? (Self.calibratedBluetoothBaselineMs + halLatencyMs) : 0
        if !isBluetoothOutput && userOffsetMs <= 0 { return 0 }
        return max(0, min((Self.capacity - 1) * 10, base + userOffsetMs))
    }

    /// Pushes `frame` into the fixed circular buffer and returns the synchronized frame
    /// delayed by `effectiveDelayMs` (zero heap allocations).
    mutating func process(_ frame: TactileFrame, bypass: Bool) -> TactileFrame {
        let delayMs = effectiveDelayMs(bypass: bypass)
        var stamped = frame
        stamped.activeBluetoothDelayMs = delayMs

        ring[writeIndex] = stamped
        let currentIdx = writeIndex
        writeIndex = (writeIndex + 1) % Self.capacity
        if filledCount < Self.capacity { filledCount += 1 }

        let delayTicks = min(Self.capacity - 1, max(0, Int((Double(delayMs) / 10.0).rounded())))
        if delayTicks == 0 {
            return stamped
        }
        guard filledCount > delayTicks else {
            var warmup = TactileFrame()
            warmup.isSilent = true
            warmup.activeBluetoothDelayMs = delayMs
            warmup.sampleRateHz = frame.sampleRateHz
            warmup.measuredDt = frame.measuredDt
            return warmup
        }
        let readIdx = (currentIdx - delayTicks + Self.capacity) % Self.capacity
        var out = ring[readIdx]
        out.activeBluetoothDelayMs = delayMs
        return out
    }

    /// Queries CoreAudio for the current default output device's UID, transport type, and HAL latency.
    static func probeDefaultOutputDevice(defaults: UserDefaults = .standard) -> (uid: String, isBluetooth: Bool, halLatencyMs: Int, userOffsetMs: Int) {
        var devID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != AudioObjectID(kAudioObjectUnknown) else {
            return ("default", false, 0, 0)
        }

        // Device UID
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let uid: String
        if AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, &uidRef) == noErr,
           let cf = uidRef?.takeRetainedValue() {
            uid = cf as String
        } else {
            uid = "dev_\(devID)"
        }

        // Transport type
        var transport: UInt32 = 0
        var trSize = UInt32(MemoryLayout<UInt32>.size)
        var trAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let isBT: Bool
        if AudioObjectGetPropertyData(devID, &trAddr, 0, nil, &trSize, &transport) == noErr {
            isBT = (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        } else {
            isBT = false
        }

        // Nominal sample rate
        var sr: Float64 = 48_000
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(devID, &srAddr, 0, nil, &srSize, &sr)
        if !sr.isFinite || sr < 8_000 { sr = 48_000 }

        // Device latency + safety offset + first output stream latency
        var devLat: UInt32 = 0
        var safetyOff: UInt32 = 0
        var u32Size = UInt32(MemoryLayout<UInt32>.size)
        var latAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(devID, &latAddr, 0, nil, &u32Size, &devLat)

        var safeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySafetyOffset,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(devID, &safeAddr, 0, nil, &u32Size, &safetyOff)

        var streamLat: UInt32 = 0
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(devID, &streamsAddr, 0, nil, &streamsSize) == noErr,
           streamsSize >= UInt32(MemoryLayout<AudioObjectID>.size) {
            let count = Int(streamsSize) / MemoryLayout<AudioObjectID>.size
            var streams = [AudioObjectID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(devID, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr,
               let firstStream = streams.first {
                var stLatAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyLatency,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var stSize = UInt32(MemoryLayout<UInt32>.size)
                _ = AudioObjectGetPropertyData(firstStream, &stLatAddr, 0, nil, &stSize, &streamLat)
            }
        }

        let totalFrames = Double(devLat) + Double(safetyOff) + Double(streamLat)
        let halMs = Int((totalFrames / sr * 1000.0).rounded())
        let savedOffset = defaults.integer(forKey: VibeDefaultsKeys.btOffsetKey(forDeviceUID: uid))
        return (uid, isBT, max(0, min(400, halMs)), max(-50, min(100, savedOffset)))
    }
}

// MARK: - Unified Synchronized Frame Payload

struct VibeLinkSyncState: Sendable {
    var frame: TactileFrame
    var velvetFadeInGain: Float         // Unified 400 ms fade-in multiplier (0...1)
    var transitionDeclickGain: Float    // #101 45 ms track-skip de-click multiplier (0...1)
    var dropDetonationLock: Bool        // Shared Pre-Drop -> Drop-Bloom detonation tick
    var predictiveDownbeatSnap: Bool    // #75 phase-locked downbeat tick (confidence > 0.75)
    var fastAGCRecenterActive: Bool     // #101 80 ms post-skip fast AGC window
    var activeDelayMs: Int
}

// MARK: - Vibe Link Coordinator

final class VibeLinkCoordinator: @unchecked Sendable {
    private let lock = NSLock()

    private var delayCompensator = DelayCompensator()

    // Unified 400 ms Velvet Fade-In state
    private var silenceElapsed: Float = 1.0
    private var velvetFadeArmed: Bool = true
    private var velvetFadeProgress: Float = 1.0

    // Pre-drop -> Drop-Bloom phase lock
    private var wasPreDropOrTense: Bool = false
    private var lastBloomLevel: Float = 0

    // #101 Track-Skip / Scrub / Automix Crossfade state
    private var transitionStartTime: Double = -10.0
    private var transitionIsCrossfade: Bool = false

    // #107 Taptic-to-Mic chassis self-echo blanking window (~22 ms)
    private var lastTapticActuationTime: Double = -10.0
    private var lastTapticActuationLevel: Float = 0
    private let selfEchoBlankWindowSec: Double = 0.022

    // #105 Interactive pulse bridge (Draw 2.0 / 4-Finger Tap -> VibeLightEngine)
    private var interactivePulseHandler: (@Sendable (Float, Int) -> Void)?

    // Optional observer for #101 transition signals into AudioAnalyzer
    private var trackTransitionHandler: (@Sendable (Bool) -> Void)?

    // Real Vibe Link runtime telemetry counters (lock-protected, zero overhead)
    private var framesSyncedCount: UInt64 = 0
    private var selfEchoBlankCount: UInt64 = 0
    private var interactiveFlashCount: UInt64 = 0
    private var lastVelvetFadeGain: Float = 1.0

    init() {
        refreshOutputRoute()
    }

    // MARK: - Route & Offset Configuration

    func refreshOutputRoute(defaults: UserDefaults = .standard) {
        let probed = DelayCompensator.probeDefaultOutputDevice(defaults: defaults)
        lock.lock()
        delayCompensator.configureRoute(
            deviceUID: probed.uid,
            isBluetooth: probed.isBluetooth,
            halLatencyMs: probed.halLatencyMs,
            userOffsetMs: probed.userOffsetMs
        )
        lock.unlock()
    }

    func configureRouteForTesting(deviceUID: String, isBluetooth: Bool, halLatencyMs: Int, userOffsetMs: Int) {
        lock.lock()
        delayCompensator.configureRoute(
            deviceUID: deviceUID,
            isBluetooth: isBluetooth,
            halLatencyMs: halLatencyMs,
            userOffsetMs: userOffsetMs
        )
        lock.unlock()
    }

    func setBluetoothOffsetMs(_ offsetMs: Int, persistIn defaults: UserDefaults = .standard) {
        let clamped = max(-50, min(100, offsetMs))
        lock.lock()
        let uid = delayCompensator.deviceUID
        delayCompensator.setUserOffsetMs(clamped)
        lock.unlock()
        defaults.set(clamped, forKey: VibeDefaultsKeys.btOffsetKey(forDeviceUID: uid))
    }

    var currentDeviceUID: String {
        lock.lock()
        defer { lock.unlock() }
        return delayCompensator.deviceUID
    }

    var currentUserOffsetMs: Int {
        lock.lock()
        defer { lock.unlock() }
        return delayCompensator.userOffsetMs
    }

    var isBluetoothOutput: Bool {
        lock.lock()
        defer { lock.unlock() }
        return delayCompensator.isBluetoothOutput
    }

    func activeDelayMs(bypass: Bool = false) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return delayCompensator.effectiveDelayMs(bypass: bypass)
    }

    func reset() {
        lock.lock()
        delayCompensator.resetBuffer()
        silenceElapsed = 1.0
        velvetFadeArmed = true
        velvetFadeProgress = 1.0
        wasPreDropOrTense = false
        lastBloomLevel = 0
        transitionStartTime = -10.0
        transitionIsCrossfade = false
        lock.unlock()
    }

    // MARK: - Hooks (#101 & #105)

    func setInteractiveLightPulseHandler(_ handler: (@Sendable (Float, Int) -> Void)?) {
        lock.lock()
        interactivePulseHandler = handler
        lock.unlock()
    }

    func setTrackTransitionHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.lock()
        trackTransitionHandler = handler
        lock.unlock()
    }

    /// Fires a keyboard backlight pulse from Draw 2.0 (`Drum Pads` / `Ripple`) or 4-Finger Tap (#105).
    func triggerInteractiveLightPulse(intensity: Float, decayMs: Int = 140) {
        let safeIntensity = vibeSanitizeFloat(intensity, min: 0, max: 1)
        let safeDecay = max(30, min(600, decayMs))
        lock.lock()
        interactiveFlashCount &+= 1
        let cb = interactivePulseHandler
        lock.unlock()
        cb?(safeIntensity, safeDecay)
    }

    /// Signals a track skip, scrub, or Automix crossfade (#101).
    func notifyTrackTransition(isCrossfade: Bool, at now: Double) {
        lock.lock()
        transitionStartTime = now
        transitionIsCrossfade = isCrossfade
        let cb = trackTransitionHandler
        lock.unlock()
        cb?(isCrossfade)
    }

    // MARK: - #107 Taptic Chassis Self-Echo Blanking

    func recordTapticActuation(at now: Double, level: Float) {
        let safeLevel = vibeSanitizeFloat(level, min: 0, max: 1)
        guard safeLevel > 0.08 else { return }
        lock.lock()
        lastTapticActuationTime = now
        lastTapticActuationLevel = safeLevel
        lock.unlock()
    }

    func isTapticSelfEchoWindow(at now: Double) -> Bool {
        lock.lock()
        let elapsed = now - lastTapticActuationTime
        let lvl = lastTapticActuationLevel
        let blanked = lvl > 0.08 && elapsed >= 0 && elapsed <= selfEchoBlankWindowSec
        if blanked {
            selfEchoBlankCount &+= 1
        }
        lock.unlock()
        return blanked
    }

    func telemetryDiagnostics(now: Double, bypass: Bool = false) -> VibeLinkTelemetry {
        lock.lock()
        let elapsed = now - lastTapticActuationTime
        let echoActive = lastTapticActuationLevel > 0.08 && elapsed >= 0 && elapsed <= selfEchoBlankWindowSec
        let snap = VibeLinkTelemetry(
            isBluetooth: delayCompensator.isBluetoothOutput,
            deviceUID: delayCompensator.deviceUID,
            halLatencyMs: delayCompensator.halLatencyMs,
            userOffsetMs: delayCompensator.userOffsetMs,
            activeDelayMs: delayCompensator.effectiveDelayMs(bypass: bypass),
            ringOccupancy: delayCompensator.ringOccupancy,
            ringCapacity: DelayCompensator.capacity,
            velvetFadeGain: lastVelvetFadeGain,
            selfEchoBlankActive: echoActive,
            selfEchoBlankCount: selfEchoBlankCount,
            interactiveFlashCount: interactiveFlashCount,
            framesSynced: framesSyncedCount
        )
        lock.unlock()
        return snap
    }

    // MARK: - Synchronized Frame Pipeline (Single Clock for Both Engines)

    /// Delays `frame` through `DelayCompensator` and computes unified fade-in, de-click,
    /// Pre-Drop -> Drop-Bloom lock, and #75 predictive downbeat alignment so Trackpad,
    /// Keyboard, and Visualizer stay 100% locked to the exact same tick.
    func processFrame(
        _ rawFrame: TactileFrame,
        now: Double,
        isLiveMic: Bool,
        isRingtone: Bool
    ) -> VibeLinkSyncState {
        let bypass = isLiveMic || isRingtone
        lock.lock()
        let synced = delayCompensator.process(rawFrame, bypass: bypass)
        let dt = vibeSafeDt(Double(synced.measuredDt))

        // Unified 400 ms Velvet Fade-In out of >= 0.45 s silence (#37 / Vibe Link)
        if synced.isSilent {
            silenceElapsed = min(10.0, silenceElapsed + dt)
            if silenceElapsed >= 0.45 {
                velvetFadeArmed = true
                velvetFadeProgress = 0
            }
        } else {
            silenceElapsed = 0
            if velvetFadeArmed {
                velvetFadeProgress = min(1.0, velvetFadeProgress + dt / 0.400)
                if velvetFadeProgress >= 1.0 {
                    velvetFadeArmed = false
                }
            } else {
                velvetFadeProgress = 1.0
            }
        }
        let t = max(0, min(1, velvetFadeProgress))
        let fadeGain = t * t * (3.0 - 2.0 * t)

        // #101 45 ms de-click & 80 ms fast-AGC window after manual track skip
        let transElapsed = now - transitionStartTime
        let fastAGC = transElapsed >= 0 && transElapsed <= 0.080
        let declickGain: Float
        if !transitionIsCrossfade && transElapsed >= 0 && transElapsed < 0.045 {
            declickGain = Float(transElapsed / 0.045)
        } else {
            declickGain = 1.0
        }

        // Pre-Drop Breath -> Drop-Bloom detonation lock
        if synced.preDropSilence || synced.riserTension > 0.48 {
            wasPreDropOrTense = true
        }
        let dropDetonation = wasPreDropOrTense && synced.dropBloom > 0.35 && synced.dropBloom > lastBloomLevel
        if dropDetonation || synced.isSilent {
            wasPreDropOrTense = false
        }
        lastBloomLevel = synced.dropBloom

        // #75 Predictive sub-tick downbeat alignment (strictly when Beat-Grid confidence > 0.75)
        let predictiveSnap = synced.beatConfidence > 0.75 &&
            (synced.isDownbeat || synced.beatPhase < 0.055 || synced.beatPhase > 0.945) &&
            (synced.kickOnset > 0.22 || synced.dropBloom > 0.30)

        let delayMs = synced.activeBluetoothDelayMs
        framesSyncedCount &+= 1
        lastVelvetFadeGain = fadeGain
        lock.unlock()

        return VibeLinkSyncState(
            frame: synced,
            velvetFadeInGain: fadeGain,
            transitionDeclickGain: declickGain,
            dropDetonationLock: dropDetonation,
            predictiveDownbeatSnap: predictiveSnap,
            fastAGCRecenterActive: fastAGC,
            activeDelayMs: delayMs
        )
    }
}
