// VibeLightEngine.swift
// VibePAD V4 — VibeLightEngine: Native Conjoined MacBook Keyboard Backlight Engine (CoreBrightness.framework)
//
// Zero third-party dependencies, zero permissions required:
// - Dynamically bridges CoreBrightness.framework's KeyboardBrightnessClient with exact ObjC IMPs
// - 1:1 Bidirectional Mac Sync: VibePAD's Brightness slider and macOS Control Center / Keyboard keys
//   are truly conjoined via setBrightness:forKeyboard: + zero-polling KeyboardBacklightBrightness notifications
// - Adaptive Full-Range Optical Engine: every song dynamically reaches 100% of your chosen Mac brightness
//   (never stuck dim near the bottom!) with smooth perceptual response and zero strobing
// - 4 Modes: Music Glow (warm sub+mid+Drop-Bloom), Beat Pulse (snappy groove hits),
//   Vocal Glow (center-vocal shimmer), Calm Breath (5.6 s cosine wave, zero audio capture)
// - Clean Keep Soft Base Glow: applies ONLY during active music/breath (24% readable floor vs 0% dark-to-bright
//   contrast); when music pauses/sleeps, keyboard ALWAYS glides smoothly back to your full Mac brightness
// - True Native macOS Ambient Light Sensor (ALS) Hand-Back:
//   - CoreBrightness's setBrightness(..., commit:false) internally asserts KeyboardBacklightABSuspend = 1,
//     which pauses corebrightnessd's ambient light sensor updates while animations are running.
//   - On teardown (toggle OFF, pause, sleep, quit, SIGTERM/SIGINT) and idle silence settle, VibeLightEngine
//     serializes via hardwareLock, runs a synchronous XPC barrier, clears KeyboardBacklightABSuspend = false
//     via BrightnessSystemClient (verified via readback), re-enables native idle dimming, and forces an
//     immediate live ALS lux re-evaluation (preserving KeyboardBacklightCurve 100% untouched).

import Foundation
import ObjectiveC.runtime
import QuartzCore

// MARK: - Keyboard Lighting Modes (2 x 2 Grid)

enum KeyboardLightMode: String, CaseIterable, Identifiable, Sendable {
    case musicGlow  = "musicGlow"
    case beatPulse  = "beatPulse"
    case vocalGlow  = "vocalGlow"
    case calmBreath = "calmBreath"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> KeyboardLightMode {
        guard let raw else { return .musicGlow }
        return KeyboardLightMode(rawValue: raw) ?? .musicGlow
    }

    var title: String {
        switch self {
        case .musicGlow:  return "Music Glow"
        case .beatPulse:  return "Beat Pulse"
        case .vocalGlow:  return "Vocal Glow"
        case .calmBreath: return "Calm Breath"
        }
    }

    var subtitle: String {
        switch self {
        case .musicGlow:  return "Full-range warm wave & drop blooms"
        case .beatPulse:  return "Crisp kick & snare groove pulses"
        case .vocalGlow:  return "Shimmers with lead vocals & melody"
        case .calmBreath: return "Slow 5.6 s wave · zero audio capture"
        }
    }

    /// True for audio-reactive modes; Calm Breath needs zero system audio or mic capture.
    var needsAudioCapture: Bool {
        self != .calmBreath
    }

    /// True when AudioAnalyzer should compute center-vocal isolation for keyboard shimmer.
    var needsVocalDSP: Bool {
        self == .vocalGlow
    }
}

// MARK: - VibeLightEngine

final class VibeLightEngine: @unchecked Sendable {

    // Exact verified KeyboardBrightnessClient & BrightnessSystemClient ObjC runtime IMP signatures
    private typealias CopyIDsIMP    = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
    private typealias GetFloatIMP   = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias GetBoolIMP    = @convention(c) (AnyObject, Selector, UInt64) -> Bool
    private typealias SetBoolIMP    = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Bool
    private typealias SetFadeIMP    = @convention(c) (AnyObject, Selector, Float, Int32, Bool, UInt64) -> Bool
    private typealias SetBrightIMP  = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
    private typealias RegNotifyIMP  = @convention(c) (AnyObject, Selector, NSArray, UInt64, @escaping @convention(block) (AnyObject?, AnyObject?) -> Void) -> Void
    private typealias UnregIMP      = @convention(c) (AnyObject, Selector) -> Void
    private typealias CopyPropKBIMP = @convention(c) (AnyObject, Selector, NSString, UInt64) -> Unmanaged<AnyObject>?
    private typealias SetPropKBIMP  = @convention(c) (AnyObject, Selector, AnyObject, NSString, UInt64) -> Bool

    private struct SelfWriteRecord {
        var value: Float = -1
        var time: CFTimeInterval = 0
    }

    private let frameworkHandle: UnsafeMutableRawPointer?
    private let clientObject: AnyObject?
    private let bscObject: AnyObject?
    private let selCopyIDs: Selector?
    private let impCopyIDs: CopyIDsIMP?
    private let selGetBrightness: Selector?
    private let impGetBrightness: GetFloatIMP?
    private let selGetAutoBrightness: Selector?
    private let impGetAutoBrightness: GetBoolIMP?
    private let selEnableAutoBrightness: Selector?
    private let impEnableAutoBrightness: SetBoolIMP?
    private let selSuspendIdleDimming: Selector?
    private let impSuspendIdleDimming: SetBoolIMP?
    private let selIsIdleDimmingSuspended: Selector?
    private let impIsIdleDimmingSuspended: GetBoolIMP?
    private let selSetBrightnessFade: Selector?
    private let impSetBrightnessFade: SetFadeIMP?
    private let selSetBrightness: Selector?
    private let impSetBrightness: SetBrightIMP?
    private let selIsBuiltIn: Selector?
    private let impIsBuiltIn: GetBoolIMP?
    private let selIsSuppressed: Selector?
    private let impIsSuppressed: GetBoolIMP?
    private let selRegisterNotify: Selector?
    private let impRegisterNotify: RegNotifyIMP?
    private let selUnregisterNotify: Selector?
    private let impUnregisterNotify: UnregIMP?
    private let selCopyPropKB: Selector?
    private let impCopyPropKB: CopyPropKBIMP?
    private let selSetPropKB: Selector?
    private let impSetPropKB: SetPropKBIMP?

    /// Strict lock hierarchy: ALWAYS acquire `hardwareLock` BEFORE `lock` (never reverse).
    /// `hardwareLock` serializes all CoreBrightness XPC mutations so no in-flight audio or
    /// Calm Breath frame can EVER write `commit:false` after `releaseAndRestore()` hands back ALS!
    private let hardwareLock = NSLock()
    private var lock = os_unfair_lock()
    private var keyboardID: UInt64 = 0
    private var hardwareAvailable: Bool = false
    private var notifyRegistered: Bool = false
    private(set) var statusMessage: String?

    // Conjoined Mac brightness & animation ownership state
    // IMPORTANT: We NEVER leave KeyboardBacklightABSuspend = 1 or disable macOS Auto-Brightness.
    // Animations use commit:false while actively modulating (keeping KeyboardBacklightCurve 100% intact),
    // and teardown/idle ALWAYS clears KeyboardBacklightABSuspend = false and restores full native ALS!
    private var userTargetBrightness: Float = 0.75
    private var preSleepBrightness: Float = -1.0
    private var isSystemOrDisplayAsleep: Bool = false
    private var ownsAnimation: Bool = false
    private var isActivelyModulating: Bool = false
    private var idleDimSuspendedByUs: Bool = false
    private var ambientSuppressed: Bool = false
    private var lastSentBrightness: Float = -1.0
    private var lastHardwareSendTime: CFTimeInterval = 0
    private var userSliderHoldUntil: CFTimeInterval = 0

    // Fixed-size ring buffer of our own recent hardware writes for airtight external-change detection
    private var selfWriteRing: [SelfWriteRecord] = Array(repeating: SelfWriteRecord(), count: 10)
    private var selfWriteCursor: Int = 0

    // Adaptive full-range optical envelopes
    private var subEnvelope: Float = 0
    private var midEnvelope: Float = 0
    private var kickEnvelope: Float = 0
    private var beatEnvelope: Float = 0
    private var vocalEnvelope: Float = 0
    private var bloomEnvelope: Float = 0
    private var clapEnvelope: Float = 0
    private var opticalPeakTracker: Float = 0.42
    private var smoothOpticalOut: Float = 0.75
    private var silenceElapsed: Float = 0
    private var hasSettledIdle: Bool = true
    private var _liveLevel: Float = 0.75
    private var _liveDropBloom: Float = 0

    // Calm Breath dedicated lightweight timer (30 Hz ONLY when Calm Breath is active; 0 Hz otherwise)
    private let breathQueue = DispatchQueue(label: "com.vibepad.lightbreath", qos: .utility)
    private var breathTimer: DispatchSourceTimer?
    private var breathRunning: Bool = false
    private var breathStartTime: CFTimeInterval = 0
    private var breathSoftBase: Bool = true

    /// Fires on Calm Breath ticks so the popover glow visualizer stays live while open.
    var onCalmBreathTelemetry: (@Sendable (Float) -> Void)?
    /// Fires when macOS ALS, Control Center, or F5/F6 keyboard brightness keys change brightness externally!
    var onExternalBrightnessChange: (@Sendable (Float) -> Void)?

    var isAvailable: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return hardwareAvailable
    }

    var liveTelemetry: (level: Float, dropBloom: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return (_liveLevel, _liveDropBloom)
    }

    var isOwningKeyboard: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return ownsAnimation
    }

    var conjoinedBrightness: Float {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return userTargetBrightness
    }

    var isAutoBrightnessEnabled: Bool {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)
        guard avail, let obj = clientObject, let sAuto = selGetAutoBrightness, let fAuto = impGetAutoBrightness else {
            return false
        }
        return fAuto(obj, sAuto, kbID)
    }

    /// Reads CoreBrightness's live `KeyboardBacklightABSuspend` flag (`true` means ALS is currently suspended).
    var isAutoBrightnessSuspended: Bool {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)
        guard avail else { return false }
        return readAutoBrightnessSuspendedUnsafe(keyboardID: kbID)
    }

    var isIdleDimmingSuspended: Bool {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)
        guard avail, let obj = clientObject, let sIdle = selIsIdleDimmingSuspended, let fIdle = impIsIdleDimmingSuspended else {
            return false
        }
        return fIdle(obj, sIdle, kbID)
    }

    var isAmbientSuppressed: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return ambientSuppressed
    }

    init() {
        let path = "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
        let handle = dlopen(path, RTLD_NOW)
        self.frameworkHandle = handle

        guard handle != nil,
              let cls: AnyClass = NSClassFromString("KeyboardBrightnessClient"),
              let obj = (cls as? NSObject.Type)?.init() else {
            self.clientObject = nil
            self.bscObject = nil
            self.selCopyIDs = nil; self.impCopyIDs = nil
            self.selGetBrightness = nil; self.impGetBrightness = nil
            self.selGetAutoBrightness = nil; self.impGetAutoBrightness = nil
            self.selEnableAutoBrightness = nil; self.impEnableAutoBrightness = nil
            self.selSuspendIdleDimming = nil; self.impSuspendIdleDimming = nil
            self.selIsIdleDimmingSuspended = nil; self.impIsIdleDimmingSuspended = nil
            self.selSetBrightnessFade = nil; self.impSetBrightnessFade = nil
            self.selSetBrightness = nil; self.impSetBrightness = nil
            self.selIsBuiltIn = nil; self.impIsBuiltIn = nil
            self.selIsSuppressed = nil; self.impIsSuppressed = nil
            self.selRegisterNotify = nil; self.impRegisterNotify = nil
            self.selUnregisterNotify = nil; self.impUnregisterNotify = nil
            self.selCopyPropKB = nil; self.impCopyPropKB = nil
            self.selSetPropKB = nil; self.impSetPropKB = nil
            self.statusMessage = "CoreBrightness unavailable on this Mac."
            return
        }

        func bind<T>(_ targetCls: AnyClass, _ name: String, _ type: T.Type) -> (Selector?, T?) {
            let sel = NSSelectorFromString(name)
            guard let m = class_getInstanceMethod(targetCls, sel) else { return (nil, nil) }
            return (sel, unsafeBitCast(method_getImplementation(m), to: T.self))
        }

        self.clientObject = obj
        (self.selCopyIDs, self.impCopyIDs)                               = bind(cls, "copyKeyboardBacklightIDs", CopyIDsIMP.self)
        (self.selGetBrightness, self.impGetBrightness)                   = bind(cls, "brightnessForKeyboard:", GetFloatIMP.self)
        (self.selGetAutoBrightness, self.impGetAutoBrightness)           = bind(cls, "isAutoBrightnessEnabledForKeyboard:", GetBoolIMP.self)
        (self.selEnableAutoBrightness, self.impEnableAutoBrightness)     = bind(cls, "enableAutoBrightness:forKeyboard:", SetBoolIMP.self)
        (self.selSuspendIdleDimming, self.impSuspendIdleDimming)         = bind(cls, "suspendIdleDimming:forKeyboard:", SetBoolIMP.self)
        (self.selIsIdleDimmingSuspended, self.impIsIdleDimmingSuspended) = bind(cls, "isIdleDimmingSuspendedOnKeyboard:", GetBoolIMP.self)
        (self.selSetBrightnessFade, self.impSetBrightnessFade)           = bind(cls, "setBrightness:fadeSpeed:commit:forKeyboard:", SetFadeIMP.self)
        (self.selSetBrightness, self.impSetBrightness)                   = bind(cls, "setBrightness:forKeyboard:", SetBrightIMP.self)
        (self.selIsBuiltIn, self.impIsBuiltIn)                           = bind(cls, "isKeyboardBuiltIn:", GetBoolIMP.self)
        (self.selIsSuppressed, self.impIsSuppressed)                     = bind(cls, "isBacklightSuppressedOnKeyboard:", GetBoolIMP.self)
        (self.selRegisterNotify, self.impRegisterNotify)                 = bind(cls, "registerNotificationForKeys:keyboardID:block:", RegNotifyIMP.self)
        (self.selUnregisterNotify, self.impUnregisterNotify)             = bind(cls, "unregisterKeyboardNotificationBlock", UnregIMP.self)

        if let bscCls: AnyClass = NSClassFromString("BrightnessSystemClient"),
           let bsc = (bscCls as? NSObject.Type)?.init() {
            self.bscObject = bsc
            (self.selCopyPropKB, self.impCopyPropKB) = bind(bscCls, "copyPropertyForKey:keyboardID:", CopyPropKBIMP.self)
            (self.selSetPropKB, self.impSetPropKB)   = bind(bscCls, "setProperty:withKey:keyboardID:", SetPropKBIMP.self)
        } else {
            self.bscObject = nil
            self.selCopyPropKB = nil; self.impCopyPropKB = nil
            self.selSetPropKB = nil; self.impSetPropKB = nil
        }

        if probeHardware() {
            installExternalBrightnessObserver()
        }
    }

    deinit {
        stopCalmBreathLoop()
        removeExternalBrightnessObserver()
        releaseAndRestore(animated: false)
    }

    // MARK: - CoreBrightness Auto-Brightness Suspension Helpers

    private func readAutoBrightnessSuspendedUnsafe(keyboardID kbID: UInt64) -> Bool {
        guard let bsc = bscObject, let sProp = selCopyPropKB, let fProp = impCopyPropKB else {
            return false
        }
        guard let val = fProp(bsc, sProp, "KeyboardBacklightABSuspend" as NSString, kbID)?.takeRetainedValue() else {
            return false
        }
        if let num = val as? NSNumber {
            return num.boolValue
        }
        return false
    }

    /// Executes an XPC barrier on `KeyboardBrightnessClient` (ensuring any preceding `setBrightness`
    /// messages on that connection have already completed in `corebrightnessd`), then clears
    /// `KeyboardBacklightABSuspend = false` on `BrightnessSystemClient` and verifies via readback!
    /// Caller MUST hold `hardwareLock`.
    private func clearAutoBrightnessSuspendLocked(keyboardID kbID: UInt64) {
        if let obj = clientObject, let sGet = selGetBrightness, let fGet = impGetBrightness {
            _ = fGet(obj, sGet, kbID)
        }
        guard let bsc = bscObject, let sSetProp = selSetPropKB, let fSetProp = impSetPropKB else {
            return
        }
        let key = "KeyboardBacklightABSuspend" as NSString
        _ = fSetProp(bsc, sSetProp, NSNumber(value: false), key, kbID)
        // Verify readback (also acts as a synchronous barrier on bsc) and retry once if still asserted
        if readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) {
            usleep(12_000)
            _ = fSetProp(bsc, sSetProp, NSNumber(value: false), key, kbID)
        }
    }

    /// Complete native macOS Ambient Light Sensor hand-back. Caller MUST hold `hardwareLock`.
    /// 1. Pre-restores brightness to `restoreTarget` (`commit:false`) so `KeyboardBacklightManualBrightness`
    ///    never stores a mid-beat dip, without touching `KeyboardBacklightCurve`.
    /// 2. Runs a synchronous XPC barrier on `KeyboardBrightnessClient`, then clears
    ///    `KeyboardBacklightABSuspend = false` (verified via readback).
    /// 3. Resumes native macOS idle dimming (`suspendIdleDimming(false)`).
    /// 4. If macOS Auto-Brightness ("Adjust keyboard brightness in low light") is enabled, triggers
    ///    an immediate live ALS lux re-evaluation (`enableAutoBrightness(false)` -> `true`) so bright
    ///    light suppression or dark-room illumination takes effect instantaneously without waiting
    ///    for a new lux delta — leaving `KeyboardBacklightCurve` 100% untouched!
    private func performNativeMacOSHandbackLocked(
        restoreTarget: Float,
        animated: Bool,
        forceImmediateALSSync: Bool,
        keyboardID kbID: UInt64
    ) {
        guard let obj = clientObject else { return }

        let abEnabled: Bool = {
            guard let sAuto = selGetAutoBrightness, let fAuto = impGetAutoBrightness else { return false }
            return fAuto(obj, sAuto, kbID)
        }()

        // Step 1: Pre-restore clean target brightness before releasing ABSuspend / re-arming ALS.
        // When forceImmediateALSSync + abEnabled are true, use fadeMs = 0 so no 140 ms ramp competes
        // with corebrightnessd's own immediate ALS transition (all calls complete inside < 0.1 ms,
        // well within a single 60 Hz / 16.67 ms hardware backlight frame).
        let fadeMs: Int32 = (forceImmediateALSSync && abEnabled) ? 0 : (animated ? 140 : 0)
        if let sFade = selSetBrightnessFade, let fFade = impSetBrightnessFade {
            _ = fFade(obj, sFade, restoreTarget, fadeMs, false, kbID)
        }

        // Step 2: Synchronous XPC barrier on KeyboardBrightnessClient + clear KeyboardBacklightABSuspend = false
        clearAutoBrightnessSuspendLocked(keyboardID: kbID)

        // Step 3: Always re-enable native macOS idle dimming
        if let sSusp = selSuspendIdleDimming, let fSusp = impSuspendIdleDimming {
            _ = fSusp(obj, sSusp, false, kbID)
        }

        // Step 4: If user has macOS Auto-Brightness enabled, immediately force live ALS lux evaluation!
        if forceImmediateALSSync, abEnabled,
           let sEnAB = selEnableAutoBrightness, let fEnAB = impEnableAutoBrightness {
            _ = fEnAB(obj, sEnAB, false, kbID)
            _ = fEnAB(obj, sEnAB, true, kbID)
        }
    }

    // MARK: - Hardware Discovery & Zero-Polling Two-Way Mac Sync

    @discardableResult
    func probeHardware() -> Bool {
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        guard let obj = clientObject,
              let sCopy = selCopyIDs, let fCopy = impCopyIDs,
              let sGet = selGetBrightness, let fGet = impGetBrightness,
              (impSetBrightnessFade != nil || impSetBrightness != nil) else {
            os_unfair_lock_lock(&lock)
            hardwareAvailable = false
            statusMessage = "No built-in backlit keyboard detected."
            os_unfair_lock_unlock(&lock)
            return false
        }

        guard let ids = fCopy(obj, sCopy)?.takeRetainedValue() as? [NSNumber], !ids.isEmpty else {
            os_unfair_lock_lock(&lock)
            hardwareAvailable = false
            statusMessage = "No built-in backlit keyboard detected."
            os_unfair_lock_unlock(&lock)
            return false
        }

        var chosen = ids[0].uint64Value
        if let sBuilt = selIsBuiltIn, let fBuilt = impIsBuiltIn {
            for num in ids {
                let candidate = num.uint64Value
                if fBuilt(obj, sBuilt, candidate) {
                    chosen = candidate
                    break
                }
            }
        }

        let hwB = vibeSanitizeFloat(fGet(obj, sGet, chosen), min: 0.0, max: 1.0, fallback: 0.75)
        let supp: Bool = {
            guard let sSupp = selIsSuppressed, let fSupp = impIsSuppressed else { return false }
            return fSupp(obj, sSupp, chosen)
        }()

        os_unfair_lock_lock(&lock)
        keyboardID = chosen
        hardwareAvailable = true
        statusMessage = nil
        userTargetBrightness = hwB
        smoothOpticalOut = hwB
        _liveLevel = hwB
        ambientSuppressed = supp
        os_unfair_lock_unlock(&lock)
        return true
    }

    private func installExternalBrightnessObserver() {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let already = notifyRegistered
        let kbID = keyboardID
        if avail && !already { notifyRegistered = true }
        os_unfair_lock_unlock(&lock)

        guard avail, !already, let obj = clientObject,
              let sReg = selRegisterNotify, let fReg = impRegisterNotify else { return }

        let keys: NSArray = ["KeyboardBacklightBrightness", "KeyboardBacklightSuppressed"]
        fReg(obj, sReg, keys, kbID) { [weak self] keyObj, valObj in
            guard let self, let keyStr = keyObj as? String else { return }
            if keyStr == "KeyboardBacklightBrightness", let num = valObj as? NSNumber {
                self.handleHardwareBrightnessNotification(num.floatValue)
            } else if keyStr == "KeyboardBacklightSuppressed", let num = valObj as? NSNumber {
                self.handleAmbientSuppressedNotification(num.boolValue)
            }
        }
    }

    private func handleAmbientSuppressedNotification(_ suppressed: Bool) {
        os_unfair_lock_lock(&lock)
        ambientSuppressed = suppressed
        os_unfair_lock_unlock(&lock)
    }

    private func removeExternalBrightnessObserver() {
        os_unfair_lock_lock(&lock)
        let wasReg = notifyRegistered
        notifyRegistered = false
        os_unfair_lock_unlock(&lock)

        guard wasReg, let obj = clientObject,
              let sUnreg = selUnregisterNotify, let fUnreg = impUnregisterNotify else { return }
        fUnreg(obj, sUnreg)
    }

    private func recordSelfWriteLocked(_ value: Float, now: CFTimeInterval) {
        selfWriteRing[selfWriteCursor] = SelfWriteRecord(value: value, time: now)
        selfWriteCursor = (selfWriteCursor + 1) % selfWriteRing.count
    }

    private func clearSelfWriteRingLocked() {
        for i in 0..<selfWriteRing.count {
            selfWriteRing[i] = SelfWriteRecord()
        }
        selfWriteCursor = 0
    }

    private func isEchoOfRecentSelfWriteLocked(_ value: Float, now: CFTimeInterval) -> Bool {
        for rec in selfWriteRing {
            if rec.time > 0 && (now - rec.time) < 0.28 && abs(rec.value - value) <= 0.022 {
                return true
            }
        }
        return false
    }

    /// Receives real-time notifications whenever macOS keyboard brightness changes (Ambient Light Sensor,
    /// Control Center, System Settings, or Keyboard Brightness keys), ignoring echoes of our own writes.
    private func handleHardwareBrightnessNotification(_ rawValue: Float) {
        let clamped = vibeSanitizeFloat(rawValue, min: 0.0, max: 1.0)
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        if isSystemOrDisplayAsleep && clamped <= 0.02 {
            // Ignore macOS's sleep-induced backlight shutoff so we never clobber userTargetBrightness to 0!
            os_unfair_lock_unlock(&lock)
            return
        }
        if isEchoOfRecentSelfWriteLocked(clamped, now: now) {
            os_unfair_lock_unlock(&lock)
            return
        }
        // Genuine external change from macOS ALS, Control Center, or Keyboard Brightness keys!
        let changed = abs(clamped - userTargetBrightness) >= 0.005
        userTargetBrightness = clamped
        if !isActivelyModulating {
            smoothOpticalOut = clamped
            _liveLevel = clamped
        }
        let cb = onExternalBrightnessChange
        os_unfair_lock_unlock(&lock)

        if changed {
            cb?(clamped)
        }
    }

    /// Reads the live hardware keyboard brightness directly from macOS CoreBrightness.
    func readCurrentHardwareBrightness() -> Float? {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)

        guard avail, let obj = clientObject, let sGet = selGetBrightness, let fGet = impGetBrightness else {
            return nil
        }
        return vibeSanitizeFloat(fGet(obj, sGet, kbID), min: 0.0, max: 1.0)
    }

    /// Refreshes conjoined brightness & ambient suppression state from macOS whenever VibePAD is idle.
    @discardableResult
    func syncFromHardwareIfIdle() -> Float? {
        guard let hw = readCurrentHardwareBrightness() else { return nil }
        let supp: Bool? = {
            os_unfair_lock_lock(&lock)
            let avail = hardwareAvailable
            let kbID = keyboardID
            os_unfair_lock_unlock(&lock)
            guard avail, let obj = clientObject, let sSupp = selIsSuppressed, let fSupp = impIsSuppressed else {
                return nil
            }
            return fSupp(obj, sSupp, kbID)
        }()
        os_unfair_lock_lock(&lock)
        if let supp { ambientSuppressed = supp }
        let modulating = isActivelyModulating
        if !modulating {
            userTargetBrightness = hw
            smoothOpticalOut = hw
            _liveLevel = hw
        }
        let result = userTargetBrightness
        os_unfair_lock_unlock(&lock)
        return result
    }

    /// Directly controls macOS's real keyboard brightness (commit: true!) so VibePAD's BRIGHTNESS
    /// slider and macOS Control Center / System Settings move 1:1 together at all times!
    func setConjoinedBrightness(_ value: Float, holdPreviewFor seconds: CFTimeInterval = 0.22) {
        let clamped = vibeSanitizeFloat(value, min: 0.0, max: 1.0)
        let now = CACurrentMediaTime()

        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let kbID = keyboardID
        userTargetBrightness = clamped
        smoothOpticalOut = clamped
        _liveLevel = clamped
        if seconds > 0 {
            userSliderHoldUntil = max(userSliderHoldUntil, now + seconds)
        }
        lastSentBrightness = clamped
        lastHardwareSendTime = now
        recordSelfWriteLocked(clamped, now: now)
        os_unfair_lock_unlock(&lock)

        guard avail, let obj = clientObject else { return }

        // Always commit user slider changes directly to macOS so Control Center & hardware stay 1:1!
        // Note: commit:true also leaves KeyboardBacklightABSuspend == 0 so native ALS remains active!
        if let sSet = selSetBrightness, let fSet = impSetBrightness {
            _ = fSet(obj, sSet, clamped, kbID)
        } else if let sFade = selSetBrightnessFade, let fFade = impSetBrightnessFade {
            _ = fFade(obj, sFade, clamped, 16, true, kbID)
        }
    }

    // MARK: - Animation Ownership & Full Native macOS Auto-Brightness Hand-Back

    /// Arms VibeLightEngine for animation without prematurely suspending idle dimming or ALS.
    /// Idle dimming is only suspended once active music/breath modulation actually begins, and
    /// immediately restored when silent or toggled off!
    func beginOwnershipIfNeeded() {
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let already = ownsAnimation
        let kbID = keyboardID
        let fallbackB = userTargetBrightness
        os_unfair_lock_unlock(&lock)

        guard avail, !already, let obj = clientObject else { return }

        let liveHw: Float = {
            guard let sGet = selGetBrightness, let fGet = impGetBrightness else { return fallbackB }
            return vibeSanitizeFloat(fGet(obj, sGet, kbID), min: 0.0, max: 1.0, fallback: fallbackB)
        }()
        let liveSupp: Bool = {
            guard let sSupp = selIsSuppressed, let fSupp = impIsSuppressed else { return false }
            return fSupp(obj, sSupp, kbID)
        }()

        os_unfair_lock_lock(&lock)
        // Guard against transient 0.0 read right after wake before corebrightnessd finishes restoring backlight
        let effectiveTarget = (liveHw <= 0.02 && !liveSupp && fallbackB > 0.02) ? fallbackB : liveHw
        userTargetBrightness = effectiveTarget
        smoothOpticalOut = effectiveTarget
        _liveLevel = effectiveTarget
        ambientSuppressed = liveSupp
        ownsAnimation = true
        isActivelyModulating = false
        idleDimSuspendedByUs = false
        hasSettledIdle = true
        lastSentBrightness = -1.0
        lastHardwareSendTime = 0
        opticalPeakTracker = 0.42
        os_unfair_lock_unlock(&lock)
    }

    /// Sleep / Display-Off safe teardown:
    /// - Stops Calm Breath and releases animation ownership WITHOUT writing `0.0` or cycling Auto-Brightness
    ///   while the display/system is asleep.
    /// - Preserves `preSleepBrightness` so macOS's sleep-time shutoff (`0.0`) never clobbers the user's brightness.
    /// - Clears `KeyboardBacklightABSuspend` and restores native idle dimming so macOS owns sleep/wake 100%.
    func handleSystemOrDisplaySleep() {
        stopCalmBreathLoop()

        hardwareLock.lock()

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let wasOwning = ownsAnimation
        let kbID = keyboardID
        if !isSystemOrDisplayAsleep {
            if userTargetBrightness > 0.02 {
                preSleepBrightness = userTargetBrightness
            }
            isSystemOrDisplayAsleep = true
        }
        ownsAnimation = false
        isActivelyModulating = false
        idleDimSuspendedByUs = false
        hasSettledIdle = true
        lastSentBrightness = -1.0
        lastHardwareSendTime = 0
        subEnvelope = 0
        midEnvelope = 0
        kickEnvelope = 0
        beatEnvelope = 0
        vocalEnvelope = 0
        bloomEnvelope = 0
        clapEnvelope = 0
        opticalPeakTracker = 0.42
        _liveDropBloom = 0
        clearSelfWriteRingLocked()
        os_unfair_lock_unlock(&lock)

        if avail, wasOwning, let obj = clientObject {
            if readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) {
                clearAutoBrightnessSuspendLocked(keyboardID: kbID)
            }
            if let sSusp = selSuspendIdleDimming, let fSusp = impSuspendIdleDimming {
                _ = fSusp(obj, sSusp, false, kbID)
            }
        }

        hardwareLock.unlock()
    }

    /// Wake / Display-On recovery:
    /// - Clears the sleep guard WITHOUT sending any XPC writes during macOS's wake transition
    ///   (writing `setBrightness` or toggling `ABSuspend` before `corebrightnessd` receives `User activity 1`
    ///   can prevent macOS from waking the keyboard out of Idle Dim!).
    /// - Passively syncs the settled hardware brightness 450 ms after wake (read-only).
    func handleSystemOrDisplayWake() {
        hardwareLock.lock()

        os_unfair_lock_lock(&lock)
        let wasAsleep = isSystemOrDisplayAsleep
        isSystemOrDisplayAsleep = false
        preSleepBrightness = -1.0
        let avail = hardwareAvailable
        os_unfair_lock_unlock(&lock)

        hardwareLock.unlock()

        // Passively read the settled hardware brightness 450 ms after wake (zero hardware writes!)
        if wasAsleep && avail {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.lock)
                let stillAsleep = self.isSystemOrDisplayAsleep
                os_unfair_lock_unlock(&self.lock)
                guard !stillAsleep else { return }
                guard let liveHw = self.syncFromHardwareIfIdle() else { return }
                os_unfair_lock_lock(&self.lock)
                let cb = self.onExternalBrightnessChange
                os_unfair_lock_unlock(&self.lock)
                cb?(liveHw)
            }
        }
    }

    /// Completely hands keyboard backlight control back to macOS native mode:
    /// - Atomically blocks all in-flight audio / Calm Breath animation writes via `hardwareLock`
    /// - Clears CoreBrightness's `KeyboardBacklightABSuspend` (which `commit:false` asserts!)
    /// - Re-enables native idle dimming
    /// - Forces an immediate live Ambient Light Sensor (ALS) lux evaluation when macOS
    ///   "Adjust keyboard brightness in low light" is enabled, so bright light immediately
    ///   dims/shuts off the keyboard and low light immediately illuminates it again!
    func releaseAndRestore(animated: Bool = true) {
        // CRITICAL: Always stop Calm Breath BEFORE acquiring hardwareLock to preserve lock ordering!
        stopCalmBreathLoop()

        hardwareLock.lock()

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let wasOwning = ownsAnimation
        let kbID = keyboardID
        let targetB = vibeSanitizeFloat(userTargetBrightness, min: 0.0, max: 1.0, fallback: 0.5)
        ownsAnimation = false
        isActivelyModulating = false
        idleDimSuspendedByUs = false
        hasSettledIdle = true
        lastSentBrightness = -1.0
        lastHardwareSendTime = 0
        subEnvelope = 0
        midEnvelope = 0
        kickEnvelope = 0
        beatEnvelope = 0
        vocalEnvelope = 0
        bloomEnvelope = 0
        clapEnvelope = 0
        opticalPeakTracker = 0.42
        smoothOpticalOut = targetB
        _liveLevel = targetB
        _liveDropBloom = 0
        clearSelfWriteRingLocked()
        os_unfair_lock_unlock(&lock)

        let needsCleanup: Bool = {
            guard avail, clientObject != nil else { return false }
            if wasOwning { return true }
            if readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) { return true }
            if let obj = clientObject, let sIdle = selIsIdleDimmingSuspended, let fIdle = impIsIdleDimmingSuspended {
                if fIdle(obj, sIdle, kbID) { return true }
            }
            return false
        }()

        if needsCleanup {
            performNativeMacOSHandbackLocked(
                restoreTarget: targetB,
                animated: animated,
                forceImmediateALSSync: true,
                keyboardID: kbID
            )
        }

        hardwareLock.unlock()

        // After macOS's ALS settles (~220 ms), sync our passive UI brightness readout (zero hardware writes!)
        if animated && needsCleanup {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self, !self.isOwningKeyboard else { return }
                guard let liveHw = self.syncFromHardwareIfIdle() else { return }
                os_unfair_lock_lock(&self.lock)
                let cb = self.onExternalBrightnessChange
                os_unfair_lock_unlock(&self.lock)
                cb?(liveHw)
            }
        }
    }

    /// Smoothly returns the keyboard to the user's FULL conjoined Mac brightness when audio stops/sleeps
    /// AND immediately clears `KeyboardBacklightABSuspend` + idle-dimming suspension so macOS's
    /// native Ambient Light Sensor stays live even while VibePAD is armed and waiting for music!
    func settleToUserBrightness() {
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let owned = ownsAnimation
        let avail = hardwareAvailable
        let kbID = keyboardID
        let wasModulating = isActivelyModulating
        let wasIdleDimSuspended = idleDimSuspendedByUs
        let targetB = vibeSanitizeFloat(userTargetBrightness, min: 0.0, max: 1.0)
        isActivelyModulating = false
        idleDimSuspendedByUs = false
        hasSettledIdle = true
        subEnvelope = 0
        midEnvelope = 0
        kickEnvelope = 0
        beatEnvelope = 0
        vocalEnvelope = 0
        bloomEnvelope = 0
        clapEnvelope = 0
        smoothOpticalOut = targetB
        _liveLevel = targetB
        _liveDropBloom = 0
        if wasModulating || wasIdleDimSuspended {
            lastSentBrightness = targetB
            lastHardwareSendTime = CACurrentMediaTime()
            recordSelfWriteLocked(targetB, now: lastHardwareSendTime)
        }
        os_unfair_lock_unlock(&lock)

        guard owned, avail else { return }
        // Only write to CoreBrightness if we actually modulated or suspended idle dimming / ALS!
        // Never send gratuitous setBrightness(commit:false) writes when already idle (e.g. right after display wake).
        guard wasModulating || wasIdleDimSuspended || readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) else { return }
        // Glide cleanly back to full brightness, clear KeyboardBacklightABSuspend, and restore idle dimming!
        performNativeMacOSHandbackLocked(
            restoreTarget: targetB,
            animated: true,
            forceImmediateALSSync: false,
            keyboardID: kbID
        )
    }

    // MARK: - Full-Range Perceptual Optical Curve Helpers (Pure & Unit-Testable)

    /// Proportional dark-room floor used ONLY while music or Calm Breath is actively pulsing:
    /// - ON: keeps keys clearly visible at ~24% of your chosen Mac brightness between beats.
    /// - OFF: full dark-to-bright contrast (dips cleanly to 0% between beats, flashes to 100% on peaks).
    static func activeMusicFloor(ceiling: Float, keepSoftBaseGlow: Bool) -> Float {
        let c = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        guard keepSoftBaseGlow, c > 0.01 else { return 0.0 }
        return min(0.28, c * 0.24)
    }

    /// Maps normalized musical energy (0...1) across the FULL range [activeFloor, ceiling]
    /// with responsive perceptual gamma (`1.38`) so peaks blaze at TRUE 100% of your Mac brightness!
    static func perceptualBrightness(
        normalizedEnergy: Float,
        dropBloom: Float,
        ceiling: Float,
        keepSoftBaseGlow: Bool,
        gamma: Float = 1.38
    ) -> Float {
        let c = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        guard c > 0.005 else { return 0.0 }

        let floorLvl = activeMusicFloor(ceiling: c, keepSoftBaseGlow: keepSoftBaseGlow)
        let e = vibeSanitizeFloat(normalizedEnergy, min: 0.0, max: 1.0)
        let bloom = vibeSanitizeFloat(dropBloom, min: 0.0, max: 1.0)
        let boosted = min(1.0, e * (1.0 + bloom * 0.22))
        let curved = powf(boosted, max(1.0, gamma))
        let mapped = floorLvl + (c - floorLvl) * curved
        return vibeSanitizeFloat(mapped, min: 0.0, max: c)
    }

    // MARK: - Audio-Reactive Tick (Shared 100 Hz Single-Pass Frame from AudioAnalyzer)

    func processAudioTick(
        frame: TactileFrame,
        mode: KeyboardLightMode,
        ceiling: Float,
        keepSoftBaseGlow: Bool,
        dt: Float = 0.010
    ) {
        guard mode.needsAudioCapture else { return }

        let safeDt = vibeSanitizeFloat(dt, min: 0.001, max: 0.050, fallback: 0.010)
        let safeCeiling = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)

        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let owned = ownsAnimation
        let suppressed = ambientSuppressed
        let kbID = keyboardID
        let holdingUserDrag = now < userSliderHoldUntil
        if owned {
            userTargetBrightness = safeCeiling
        }
        os_unfair_lock_unlock(&lock)

        // Strict ownership gate: NEVER auto-reacquire ownership after releaseAndRestore()!
        guard avail, owned else { return }
        if holdingUserDrag || suppressed {
            return
        }

        // When audio is silent/calibrating: glide smoothly BACK to the user's full Mac brightness
        // and immediately release KeyboardBacklightABSuspend + idle dimming so macOS ALS stays live!
        if frame.isSilent || frame.isCalibratingMic || safeCeiling <= 0.005 {
            os_unfair_lock_lock(&lock)
            silenceElapsed = min(2.0, silenceElapsed + safeDt)
            subEnvelope *= 0.85
            midEnvelope *= 0.85
            kickEnvelope *= 0.80
            beatEnvelope *= 0.80
            vocalEnvelope *= 0.85
            bloomEnvelope *= 0.86
            clapEnvelope *= 0.78

            // After 0.55 s of genuine silence, glide cleanly back up to your normal Mac brightness!
            let restTarget: Float = (silenceElapsed >= 0.55 || safeCeiling <= 0.005)
                ? safeCeiling
                : Self.activeMusicFloor(ceiling: safeCeiling, keepSoftBaseGlow: keepSoftBaseGlow)
            let glideAlpha: Float = silenceElapsed >= 0.55 ? 0.09 : 0.14
            smoothOpticalOut += (restTarget - smoothOpticalOut) * glideAlpha
            let outVal = vibeSanitizeFloat(smoothOpticalOut, min: 0.0, max: safeCeiling)
            let justSettled = (silenceElapsed >= 0.55) && abs(outVal - safeCeiling) < 0.012 && !hasSettledIdle
            if justSettled {
                smoothOpticalOut = safeCeiling
                hasSettledIdle = true
                isActivelyModulating = false
            }
            let stillGliding = !hasSettledIdle
            _liveLevel = justSettled ? safeCeiling : outVal
            _liveDropBloom = bloomEnvelope
            os_unfair_lock_unlock(&lock)

            if justSettled {
                finishIdleSettleToNativeALS(targetB: safeCeiling, keyboardID: kbID)
            } else if stillGliding {
                writeAnimationBrightness(outVal, fadeMs: 55, keyboardID: kbID, force: false)
            }
            return
        }

        let fSub    = vibeSanitizeFloat(frame.subBass, min: 0, max: 1)
        let fMid    = vibeSanitizeFloat(frame.midHarmony, min: 0, max: 1)
        let fKick   = vibeSanitizeFloat(frame.kickOnset, min: 0, max: 1)
        let fRhythm = vibeSanitizeFloat(frame.rhythmOnset, min: 0, max: 1)
        let fVocal  = vibeSanitizeFloat(frame.vocalEnergy, min: 0, max: 1)
        let fSyll   = vibeSanitizeFloat(frame.syllableOnset, min: 0, max: 1)
        let fBloom  = vibeSanitizeFloat(frame.dropBloom, min: 0, max: 1)
        let fClap   = vibeSanitizeFloat(frame.clapOnset, min: 0, max: 1)
        let fRing   = vibeSanitizeFloat(frame.ringtoneEnergy, min: 0, max: 1)

        os_unfair_lock_lock(&lock)
        guard ownsAnimation else {
            os_unfair_lock_unlock(&lock)
            return
        }
        silenceElapsed = 0
        hasSettledIdle = false
        isActivelyModulating = true

        // Responsive optical envelopes
        let subAlpha = fSub > subEnvelope ? (1.0 - expf(-safeDt / 0.018)) : (1.0 - expf(-safeDt / 0.110))
        subEnvelope += (fSub - subEnvelope) * subAlpha

        let midAlpha = fMid > midEnvelope ? (1.0 - expf(-safeDt / 0.024)) : (1.0 - expf(-safeDt / 0.135))
        midEnvelope += (fMid - midEnvelope) * midAlpha

        if fKick > kickEnvelope {
            kickEnvelope = min(1.0, fKick)
        } else {
            kickEnvelope *= expf(-safeDt / 0.095)
        }

        let beatHit = max(fKick, fRhythm * 0.88)
        if beatHit > beatEnvelope {
            beatEnvelope = min(1.0, beatHit)
        } else {
            beatEnvelope *= expf(-safeDt / 0.130)
        }

        let vocTarget = max(fVocal, fSyll * 0.90)
        let vocAlpha = vocTarget > vocalEnvelope ? (1.0 - expf(-safeDt / 0.020)) : (1.0 - expf(-safeDt / 0.140))
        vocalEnvelope += (vocTarget - vocalEnvelope) * vocAlpha

        let bloomAlpha = fBloom > bloomEnvelope ? (1.0 - expf(-safeDt / 0.018)) : (1.0 - expf(-safeDt / 0.420))
        bloomEnvelope += (fBloom - bloomEnvelope) * bloomAlpha

        if fClap > 0.25 && fClap > clapEnvelope {
            clapEnvelope = min(1.0, fClap)
        } else {
            clapEnvelope *= expf(-safeDt / 0.200)
        }

        let rawDrive: Float
        let targetFadeMs: Int32
        let modeGamma: Float

        if fRing > 0.08 {
            rawDrive = min(1.0, fRing * 0.95 + frame.ringtoneOnset * 0.45)
            targetFadeMs = 22
            modeGamma = 1.30
        } else {
            switch mode {
            case .musicGlow:
                // Warm full-range musical wave: rides bass, melody, kicks, Drop-Bloom, and Live Mic claps!
                rawDrive = min(1.25, subEnvelope * 0.56 + midEnvelope * 0.42 + kickEnvelope * 0.42 + clapEnvelope * 0.85)
                targetFadeMs = 28
                modeGamma = 1.38

            case .beatPulse:
                // High-impact groove flashes snapping straight to 100% of your Mac brightness on every hit!
                rawDrive = min(1.25, beatEnvelope * 1.12 + subEnvelope * 0.18 + clapEnvelope * 1.0)
                targetFadeMs = beatHit > 0.30 ? 14 : 34
                modeGamma = 1.28

            case .vocalGlow:
                // Luminous vocal & melodic shimmer riding lead phrasing up to full brightness
                let melodicBed = midEnvelope * 0.34
                rawDrive = min(1.25, max(vocalEnvelope * 1.08, melodicBed) + clapEnvelope * 0.85)
                targetFadeMs = 32
                modeGamma = 1.35

            case .calmBreath:
                rawDrive = 0
                targetFadeMs = 50
                modeGamma = 1.35
            }
        }

        // Adaptive Optical Peak Normalizer: guarantees EVERY song reaches full 100% of your Mac brightness!
        if rawDrive > opticalPeakTracker {
            opticalPeakTracker += (rawDrive - opticalPeakTracker) * 0.28
        } else {
            opticalPeakTracker = max(0.36, opticalPeakTracker * 0.9965)
        }
        let normalizedEnergy = min(1.0, rawDrive / max(0.36, opticalPeakTracker))

        let targetBrightness = Self.perceptualBrightness(
            normalizedEnergy: normalizedEnergy,
            dropBloom: bloomEnvelope,
            ceiling: safeCeiling,
            keepSoftBaseGlow: keepSoftBaseGlow,
            gamma: modeGamma
        )

        // Silky micro-glide anti-flicker smoothing (snappy 12 ms rise, lush 42 ms fall)
        let outTau: Float = targetBrightness > smoothOpticalOut ? 0.012 : 0.042
        let outAlpha = 1.0 - expf(-safeDt / outTau)
        smoothOpticalOut += (targetBrightness - smoothOpticalOut) * outAlpha
        let finalB = vibeSanitizeFloat(smoothOpticalOut, min: 0.0, max: safeCeiling)

        _liveLevel = finalB
        _liveDropBloom = bloomEnvelope
        os_unfair_lock_unlock(&lock)

        writeAnimationBrightness(finalB, fadeMs: targetFadeMs, keyboardID: kbID, force: false)
    }

    // MARK: - Calm Breath Mode (Zero Audio Capture, ~5.6 s Full-Range Cosine Breathing Wave)

    func updateCalmBreathParams(ceiling: Float, keepSoftBaseGlow: Bool) {
        os_unfair_lock_lock(&lock)
        userTargetBrightness = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        breathSoftBase = keepSoftBaseGlow
        os_unfair_lock_unlock(&lock)
    }

    func startCalmBreathLoop(ceiling: Float, keepSoftBaseGlow: Bool) {
        beginOwnershipIfNeeded()
        updateCalmBreathParams(ceiling: ceiling, keepSoftBaseGlow: keepSoftBaseGlow)

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let alreadyRunning = breathRunning
        if avail && !alreadyRunning {
            breathRunning = true
            isActivelyModulating = true
            hasSettledIdle = false
            breathStartTime = CACurrentMediaTime()
        }
        os_unfair_lock_unlock(&lock)

        guard avail, !alreadyRunning else { return }

        breathQueue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(flags: [], queue: self.breathQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in
                self?.stepCalmBreath()
            }
            self.breathTimer = timer
            timer.resume()
        }
    }

    func stopCalmBreathLoop() {
        breathQueue.sync { [weak self] in
            guard let self else { return }
            self.breathTimer?.cancel()
            self.breathTimer = nil
            os_unfair_lock_lock(&self.lock)
            self.breathRunning = false
            self.isActivelyModulating = false
            os_unfair_lock_unlock(&self.lock)
        }
    }

    static func calmBreathValue(elapsedSeconds: Double, ceiling: Float, keepSoftBaseGlow: Bool) -> Float {
        let c = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        guard c > 0.005 else { return 0.0 }
        let period = 5.6
        let phase = (elapsedSeconds / period) * 2.0 * .pi
        let wave = Float(0.5 - 0.5 * cos(phase))
        let shaped = powf(max(0.0, min(1.0, wave)), 1.45)
        let baseFloor = keepSoftBaseGlow ? min(0.28, c * 0.24) : min(0.03, c * 0.04)
        return vibeSanitizeFloat(baseFloor + (c - baseFloor) * shaped, min: 0.0, max: c)
    }

    private func stepCalmBreath() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        guard breathRunning, hardwareAvailable, ownsAnimation, !ambientSuppressed else {
            os_unfair_lock_unlock(&lock)
            return
        }
        if now < userSliderHoldUntil {
            os_unfair_lock_unlock(&lock)
            return
        }
        let elapsed = max(0.0, now - breathStartTime)
        let ceiling = userTargetBrightness
        let softBase = breathSoftBase
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)

        let val = Self.calmBreathValue(elapsedSeconds: elapsed, ceiling: ceiling, keepSoftBaseGlow: softBase)

        os_unfair_lock_lock(&lock)
        smoothOpticalOut = val
        _liveLevel = val
        _liveDropBloom = 0
        os_unfair_lock_unlock(&lock)

        writeAnimationBrightness(val, fadeMs: 50, keyboardID: kbID, force: false)
        onCalmBreathTelemetry?(val)
    }

    // MARK: - Onboarding Gentle Keyboard Glow Preview

    func playWelcomeGlowPreview() {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let alreadyOwned = ownsAnimation
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)

        guard avail, !alreadyOwned, clientObject != nil else { return }

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self, let obj = self.clientObject else { return }
            let origB = self.readCurrentHardwareBrightness() ?? 0.50

            func writePreviewStep(_ target: Float) -> Bool {
                self.hardwareLock.lock()
                defer { self.hardwareLock.unlock() }
                if self.isOwningKeyboard { return false }
                if let sSusp = self.selSuspendIdleDimming, let fSusp = self.impSuspendIdleDimming {
                    _ = fSusp(obj, sSusp, true, kbID)
                }
                if let sFade = self.selSetBrightnessFade, let fFade = self.impSetBrightnessFade {
                    self.recordSelfWrite(target)
                    _ = fFade(obj, sFade, target, 220, false, kbID)
                }
                return true
            }

            guard writePreviewStep(1.0) else { return }
            usleep(280_000)
            guard writePreviewStep(max(0.10, origB * 0.35)) else { return }
            usleep(260_000)
            guard writePreviewStep(origB) else { return }
            usleep(240_000)

            // Always hand full native ALS + idle dimming cleanly back to macOS after the preview!
            self.hardwareLock.lock()
            if !self.isOwningKeyboard {
                os_unfair_lock_lock(&self.lock)
                self.clearSelfWriteRingLocked()
                os_unfair_lock_unlock(&self.lock)
                self.performNativeMacOSHandbackLocked(
                    restoreTarget: origB,
                    animated: false,
                    forceImmediateALSSync: true,
                    keyboardID: kbID
                )
            }
            self.hardwareLock.unlock()
        }
    }

    private func recordSelfWrite(_ value: Float) {
        os_unfair_lock_lock(&lock)
        recordSelfWriteLocked(value, now: CACurrentMediaTime())
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Idle Silence ALS Release & Atomic Animation Hardware Writer

    /// Called once when audio silence finishes gliding back to `targetB`: releases `KeyboardBacklightABSuspend`
    /// and idle-dimming suspension so macOS ALS remains active while VibePAD waits for the next song!
    private func finishIdleSettleToNativeALS(targetB: Float, keyboardID kbID: UInt64) {
        let clamped = vibeSanitizeFloat(targetB, min: 0.0, max: 1.0)
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let stillOwnedIdle = ownsAnimation && hasSettledIdle && !isActivelyModulating
        if stillOwnedIdle {
            idleDimSuspendedByUs = false
            lastSentBrightness = clamped
            lastHardwareSendTime = CACurrentMediaTime()
            recordSelfWriteLocked(clamped, now: lastHardwareSendTime)
        }
        os_unfair_lock_unlock(&lock)

        guard stillOwnedIdle else { return }
        performNativeMacOSHandbackLocked(
            restoreTarget: clamped,
            animated: true,
            forceImmediateALSSync: false,
            keyboardID: kbID
        )
    }

    /// Delta-throttled, lock-serialized animation writer. Re-verifies `ownsAnimation && !ambientSuppressed`
    /// INSIDE `hardwareLock` so zero stale frames can EVER write `commit:false` after `releaseAndRestore()`!
    private func writeAnimationBrightness(
        _ value: Float,
        fadeMs: Int32,
        keyboardID kbID: UInt64,
        force: Bool
    ) {
        let clamped = vibeSanitizeFloat(value, min: 0.0, max: 1.0)
        let now = CACurrentMediaTime()

        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        guard ownsAnimation, hardwareAvailable, !ambientSuppressed else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let delta = abs(clamped - lastSentBrightness)
        let dtSinceSend = now - lastHardwareSendTime
        let shouldSend = force || lastSentBrightness < 0 || (delta >= 0.008 && dtSinceSend >= 0.014)
        let needSuspendIdle = shouldSend && !idleDimSuspendedByUs
        if shouldSend {
            lastSentBrightness = clamped
            lastHardwareSendTime = now
            recordSelfWriteLocked(clamped, now: now)
            if needSuspendIdle {
                idleDimSuspendedByUs = true
            }
        }
        os_unfair_lock_unlock(&lock)

        guard shouldSend, let obj = clientObject else { return }
        if needSuspendIdle, let sSusp = selSuspendIdleDimming, let fSusp = impSuspendIdleDimming {
            _ = fSusp(obj, sSusp, true, kbID)
        }
        if let sFade = selSetBrightnessFade, let fFade = impSetBrightnessFade {
            _ = fFade(obj, sFade, clamped, max(0, min(500, fadeMs)), false, kbID)
        } else if let sSet = selSetBrightness, let fSet = impSetBrightness {
            _ = fSet(obj, sSet, clamped, kbID)
        }
    }
}
