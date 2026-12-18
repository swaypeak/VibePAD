// VibeLightEngine.swift
// VibePAD V5 — Native Conjoined MacBook Keyboard Backlight Engine (CoreBrightness.framework)
//
// Preserves 100% of V4 Build 15's CoreBrightness ObjC IMPs, 1:1 Conjoined Mac Sync, and true
// native macOS ALS handback while adding all V5 fixes & upgrades:
// - VL-1: Strict `!isSystemOrDisplayAsleep` guard in every XPC writer, Calm Breath, idle settle & pulse
// - VL-2: External ALS / F5-F6 arbitration (`lastExternalChangeTime`) so audio ticks never clobber keys
// - VL-3: Fine-step echo tolerance (`<= 0.008`, or `<= 0.012` within 120 ms) so Option+Shift+F5/F6 works
// - VL-4: Silence pause glides UPWARD to full brightness (never dipping darker before restoring)
// - VL-5: Generation-guarded non-blocking welcome preview (zero usleep #118) + passive wake re-probe
// - 6 calibrated modes (Music Glow, Beat Pulse, Cinema Glow, Vocal Glow, Auto Scene, Calm Breath) + Studio rig
// - #98 Scene-aware opticalPeakTracker, #99 Zero-lag transient bypass, #93 dt-invariant filters,
//   #21 High-BPM (> 145 BPM) anti-flicker eye comfort, #36 Vocal Vibrato ±8% shimmer,
//   #37 Unified 400 ms Velvet Fade-In, #38 Dual-Layer Bass+Snare contrast, #16 Stereo Width lift,
//   Pre-Drop Breath, Section 3.0.B #3 Hardware-Interpolated XPC Coalescing (~55% fewer wakeups),
//   and #105/#85 `triggerInteractivePulse(intensity:decayMs:)` with automatic ALS handback.

import Foundation
import ObjectiveC.runtime
import QuartzCore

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
    private let hardwareLock = NSLock()
    private var lock = os_unfair_lock()
    private var keyboardID: UInt64 = 0
    private var hardwareAvailable: Bool = false
    private var mockHardwareMode: Bool = false
    private var notifyRegistered: Bool = false
    private(set) var statusMessage: String?

    // Conjoined Mac brightness & animation ownership state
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

    // VL-2 External change arbitration (prevents stale audio-tick ceiling from clobbering F5/F6 or ALS)
    private var lastExternalChangeTime: CFTimeInterval = -10.0
    private var lastSliderPushTime: CFTimeInterval = -10.0
    private var externalChangeRevision: UInt64 = 0

    // Fixed-size ring buffer of recent self-writes (VL-3 tightened echo tolerance)
    private var selfWriteRing: [SelfWriteRecord] = Array(repeating: SelfWriteRecord(), count: 10)
    private var selfWriteCursor: Int = 0

    // Adaptive full-range optical envelopes (#93 dt-invariant)
    private var subEnvelope: Float = 0
    private var midEnvelope: Float = 0
    private var kickEnvelope: Float = 0
    private var snareEnvelope: Float = 0
    private var beatEnvelope: Float = 0
    private var vocalEnvelope: Float = 0
    private var cinemaLFEEnvelope: Float = 0
    private var cinemaImpactEnvelope: Float = 0
    private var bloomEnvelope: Float = 0
    private var clapEnvelope: Float = 0
    private var smoothAutoSceneBlend: Float = 0.0 // 0 = Beat/Music Glow, 1 = Vocal Glow
    private var opticalPeakTracker: Float = 0.42
    private var smoothOpticalOut: Float = 0.75
    private var silenceElapsed: Float = 0
    private var internalFadeInProgress: Float = 1.0
    private var hasSettledIdle: Bool = true
    private var _liveLevel: Float = 0.75
    private var _liveDropBloom: Float = 0

    // Real CoreBrightness XPC telemetry counters (lock-protected, zero idle overhead)
    private var xpcWriteCount: UInt64 = 0
    private var xpcCoalescedSkips: UInt64 = 0
    private var transientSnapCount: UInt64 = 0
    private var lastFadeMsSent: Int32 = 0
    private var lastXPCWriteMs: Double = 0
    private var xpcTimestamps: [CFTimeInterval] = Array(repeating: 0, count: 16)
    private var xpcTimestampCursor: Int = 0
    private var xpcTimestampFilled: Int = 0

    // Calm Breath dedicated lightweight timer (30 Hz ONLY when active; 0 Hz otherwise)
    private let breathQueue = DispatchQueue(label: "com.vibepad.lightbreath", qos: .utility)
    private var breathTimer: DispatchSourceTimer?
    private var breathRunning: Bool = false
    private var breathStartTime: CFTimeInterval = 0
    private var breathSoftBase: Bool = true

    // Non-blocking preview & interactive pulse scheduling (#118 zero usleep, VL-5, #105)
    private let pulseQueue = DispatchQueue(label: "com.vibepad.lightpulse", qos: .userInteractive)
    private var previewGeneration: UInt64 = 0
    private var interactivePulseGeneration: UInt64 = 0
    private var interactiveSettleWork: DispatchWorkItem?
    private var interactiveDecayWork: DispatchWorkItem?

    /// Fires on Calm Breath ticks so the popover glow visualizer stays live while open.
    var onCalmBreathTelemetry: (@Sendable (Float) -> Void)?
    /// Fires when macOS ALS, Control Center, or F5/F6 keyboard brightness keys change brightness externally.
    var onExternalBrightnessChange: (@Sendable (Float) -> Void)?
    /// Optional mock XPC sink for automated testing (receives brightness, fadeMs, isTransient).
    var onMockHardwareWrite: (@Sendable (Float, Int32, Bool) -> Void)?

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

    func telemetryDiagnostics(now: CFTimeInterval = CACurrentMediaTime()) -> VibeLightTelemetry {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let owning = ownsAnimation
        let mod = isActivelyModulating
        let supp = ambientSuppressed
        let live = _liveLevel
        let ceiling = userTargetBrightness
        let fadeMs = lastFadeMsSent
        let writeMs = lastXPCWriteMs
        let writes = xpcWriteCount
        let skips = xpcCoalescedSkips
        let snaps = transientSnapCount
        let lastSend = lastHardwareSendTime

        var recentCount = 0
        var oldestRecent: CFTimeInterval = .greatestFiniteMagnitude
        var newestRecent: CFTimeInterval = 0
        let count = min(xpcTimestampFilled, xpcTimestamps.count)
        for i in 0..<count {
            let ts = xpcTimestamps[i]
            if ts > 0 && (now - ts) >= 0 && (now - ts) <= 0.45 {
                recentCount += 1
                if ts < oldestRecent { oldestRecent = ts }
                if ts > newestRecent { newestRecent = ts }
            }
        }
        os_unfair_lock_unlock(&lock)

        let rateHz: Double
        if recentCount >= 2 {
            rateHz = min(120.0, Double(recentCount - 1) / max(0.03, newestRecent - oldestRecent))
        } else {
            rateHz = 0.0
        }
        let totalAttempts = writes &+ skips
        let savingsPct: Float = totalAttempts > 0 ? Float(Double(skips) / Double(totalAttempts) * 100.0) : 0.0
        let idleAge = lastSend > 0 ? max(0, now - lastSend) : 10.0

        return VibeLightTelemetry(
            isAvailable: avail,
            isOwning: owning,
            isModulating: mod,
            ambientSuppressed: supp,
            liveLevel: live,
            userCeiling: ceiling,
            lastFadeMs: fadeMs,
            lastXPCWriteMs: idleAge > 1.2 ? 0.0 : writeMs,
            xpcWriteCount: writes,
            xpcCoalescedSkips: skips,
            transientSnapCount: snaps,
            xpcRateHz: rateHz,
            coalesceSavingsPercent: vibeSanitizeFloat(savingsPct, min: 0, max: 100)
        )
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

    var currentExternalChangeRevision: UInt64 {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return externalChangeRevision
    }

    var isAutoBrightnessEnabled: Bool {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)
        guard avail, !mock, let obj = clientObject, let sAuto = selGetAutoBrightness, let fAuto = impGetAutoBrightness else {
            return false
        }
        return fAuto(obj, sAuto, kbID)
    }

    var isAutoBrightnessSuspended: Bool {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)
        guard avail, !mock else { return false }
        return readAutoBrightnessSuspendedUnsafe(keyboardID: kbID)
    }

    var isIdleDimmingSuspended: Bool {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)
        guard avail, !mock, let obj = clientObject, let sIdle = selIsIdleDimmingSuspended, let fIdle = impIsIdleDimmingSuspended else {
            return false
        }
        return fIdle(obj, sIdle, kbID)
    }

    var isAmbientSuppressed: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return ambientSuppressed
    }

    init(skipHardwareProbe: Bool = false) {
        if skipHardwareProbe {
            self.frameworkHandle = nil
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
            return
        }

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

    // MARK: - Testing Helpers (Zero Hardware Side Effects)

    func configureMockHardwareForTesting(initialBrightness: Float = 0.80) {
        hardwareLock.lock()
        os_unfair_lock_lock(&lock)
        mockHardwareMode = true
        hardwareAvailable = true
        keyboardID = 1
        userTargetBrightness = vibeSanitizeFloat(initialBrightness, min: 0, max: 1)
        smoothOpticalOut = userTargetBrightness
        _liveLevel = userTargetBrightness
        ownsAnimation = true
        isSystemOrDisplayAsleep = false
        ambientSuppressed = false
        lastSentBrightness = -1.0
        lastHardwareSendTime = 0
        os_unfair_lock_unlock(&lock)
        hardwareLock.unlock()
    }

    func simulateExternalHardwareBrightnessForTesting(_ rawValue: Float) {
        handleHardwareBrightnessNotification(rawValue)
    }

    // MARK: - CoreBrightness Auto-Brightness Suspension Helpers (Zero usleep #118)

    private func readAutoBrightnessSuspendedUnsafe(keyboardID kbID: UInt64) -> Bool {
        guard let bsc = bscObject, let sProp = selCopyPropKB, let fProp = impCopyPropKB else {
            return false
        }
        guard let val = fProp(bsc, sProp, "KeyboardBacklightABSuspend" as NSString, kbID)?.takeRetainedValue() else {
            return false
        }
        return (val as? NSNumber)?.boolValue ?? false
    }

    /// Synchronous XPC barrier + clears `KeyboardBacklightABSuspend = false` without blocking `usleep`.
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
        // Synchronous readback barrier; re-assert once immediately if still latched (zero usleep #118)
        if readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) {
            if let obj = clientObject, let sGet = selGetBrightness, let fGet = impGetBrightness {
                _ = fGet(obj, sGet, kbID)
            }
            _ = fSetProp(bsc, sSetProp, NSNumber(value: false), key, kbID)
        }
    }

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

        let fadeMs: Int32 = (forceImmediateALSSync && abEnabled) ? 0 : (animated ? 140 : 0)
        if let sFade = selSetBrightnessFade, let fFade = impSetBrightnessFade {
            _ = fFade(obj, sFade, restoreTarget, fadeMs, false, kbID)
        }

        clearAutoBrightnessSuspendLocked(keyboardID: kbID)

        if let sSusp = selSuspendIdleDimming, let fSusp = impSuspendIdleDimming {
            _ = fSusp(obj, sSusp, false, kbID)
        }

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

        os_unfair_lock_lock(&lock)
        let isMock = mockHardwareMode
        os_unfair_lock_unlock(&lock)
        if isMock { return true }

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
        let mock = mockHardwareMode
        let already = notifyRegistered
        let kbID = keyboardID
        if avail && !mock && !already { notifyRegistered = true }
        os_unfair_lock_unlock(&lock)

        guard avail, !mock, !already, let obj = clientObject,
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

    /// VL-3 fix: tightened echo tolerance (`<= 0.008`, or `<= 0.012` within 120 ms) so macOS
    /// Option+Shift+F5/F6 fine brightness steps (`1/64 = 0.0156`) are NEVER swallowed as self-echoes!
    private func isEchoOfRecentSelfWriteLocked(_ value: Float, now: CFTimeInterval) -> Bool {
        for rec in selfWriteRing {
            guard rec.time > 0 else { continue }
            let age = now - rec.time
            if age < 0 { continue }
            let diff = abs(rec.value - value)
            if age < 0.12 && diff <= 0.012 { return true }
            if age < 0.26 && diff <= 0.008 { return true }
        }
        return false
    }

    private func handleHardwareBrightnessNotification(_ rawValue: Float) {
        let clamped = vibeSanitizeFloat(rawValue, min: 0.0, max: 1.0)
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        if isSystemOrDisplayAsleep && clamped <= 0.02 {
            os_unfair_lock_unlock(&lock)
            return
        }
        if isEchoOfRecentSelfWriteLocked(clamped, now: now) {
            os_unfair_lock_unlock(&lock)
            return
        }
        let changed = abs(clamped - userTargetBrightness) >= 0.004
        userTargetBrightness = clamped
        lastExternalChangeTime = now // VL-2 arbitration timestamp
        externalChangeRevision &+= 1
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

    func readCurrentHardwareBrightness() -> Float? {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let mockVal = userTargetBrightness
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)

        if mock { return mockVal }
        guard avail, let obj = clientObject, let sGet = selGetBrightness, let fGet = impGetBrightness else {
            return nil
        }
        return vibeSanitizeFloat(fGet(obj, sGet, kbID), min: 0.0, max: 1.0)
    }

    @discardableResult
    func syncFromHardwareIfIdle() -> Float? {
        guard let hw = readCurrentHardwareBrightness() else { return nil }
        let supp: Bool? = {
            os_unfair_lock_lock(&lock)
            let avail = hardwareAvailable
            let mock = mockHardwareMode
            let kbID = keyboardID
            os_unfair_lock_unlock(&lock)
            guard avail, !mock, let obj = clientObject, let sSupp = selIsSuppressed, let fSupp = impIsSuppressed else {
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

    func setConjoinedBrightness(_ value: Float, holdPreviewFor seconds: CFTimeInterval = 0.22) {
        let clamped = vibeSanitizeFloat(value, min: 0.0, max: 1.0)
        let now = CACurrentMediaTime()

        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let asleep = isSystemOrDisplayAsleep
        let kbID = keyboardID
        userTargetBrightness = clamped
        lastSliderPushTime = now
        externalChangeRevision = 0
        smoothOpticalOut = clamped
        _liveLevel = clamped
        if seconds > 0 {
            userSliderHoldUntil = max(userSliderHoldUntil, now + seconds)
        }
        lastSentBrightness = clamped
        lastHardwareSendTime = now
        recordSelfWriteLocked(clamped, now: now)
        let mockHook = onMockHardwareWrite
        os_unfair_lock_unlock(&lock)

        guard avail, !asleep else { return }
        if mock {
            mockHook?(clamped, 16, true)
            return
        }
        guard let obj = clientObject else { return }

        if let sSet = selSetBrightness, let fSet = impSetBrightness {
            _ = fSet(obj, sSet, clamped, kbID)
        } else if let sFade = selSetBrightnessFade, let fFade = impSetBrightnessFade {
            _ = fFade(obj, sFade, clamped, 16, true, kbID)
        }
    }

    // MARK: - Animation Ownership & Full Native macOS ALS Handback

    func beginOwnershipIfNeeded() {
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let already = ownsAnimation
        let asleep = isSystemOrDisplayAsleep
        let kbID = keyboardID
        let fallbackB = userTargetBrightness
        os_unfair_lock_unlock(&lock)

        guard avail, !already, !asleep else { return }

        if mock {
            os_unfair_lock_lock(&lock)
            ownsAnimation = true
            isActivelyModulating = false
            idleDimSuspendedByUs = false
            hasSettledIdle = true
            lastSentBrightness = -1.0
            lastHardwareSendTime = 0
            opticalPeakTracker = 0.42
            os_unfair_lock_unlock(&lock)
            return
        }

        guard let obj = clientObject else { return }

        let liveHw: Float = {
            guard let sGet = selGetBrightness, let fGet = impGetBrightness else { return fallbackB }
            return vibeSanitizeFloat(fGet(obj, sGet, kbID), min: 0.0, max: 1.0, fallback: fallbackB)
        }()
        let liveSupp: Bool = {
            guard let sSupp = selIsSuppressed, let fSupp = impIsSuppressed else { return false }
            return fSupp(obj, sSupp, kbID)
        }()

        os_unfair_lock_lock(&lock)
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

    func handleSystemOrDisplaySleep() {
        stopCalmBreathLoop()
        cancelPendingPulsesAndPreview()

        hardwareLock.lock()

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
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
        resetEnvelopesLocked()
        clearSelfWriteRingLocked()
        os_unfair_lock_unlock(&lock)

        if avail, !mock, wasOwning, let obj = clientObject {
            if readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) {
                clearAutoBrightnessSuspendLocked(keyboardID: kbID)
            }
            if let sSusp = selSuspendIdleDimming, let fSusp = impSuspendIdleDimming {
                _ = fSusp(obj, sSusp, false, kbID)
            }
        }

        hardwareLock.unlock()
    }

    func handleSystemOrDisplayWake() {
        hardwareLock.lock()

        os_unfair_lock_lock(&lock)
        let wasAsleep = isSystemOrDisplayAsleep
        isSystemOrDisplayAsleep = false
        preSleepBrightness = -1.0
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        os_unfair_lock_unlock(&lock)

        hardwareLock.unlock()

        // VL-5: passively re-validate hardware availability if previously unavailable (zero XPC writes!)
        if !avail && !mock {
            if probeHardware() {
                installExternalBrightnessObserver()
            }
            return
        }

        if wasAsleep && avail && !mock {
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

    func releaseAndRestore(animated: Bool = true) {
        stopCalmBreathLoop()
        cancelPendingPulsesAndPreview()

        hardwareLock.lock()

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let wasOwning = ownsAnimation
        let asleep = isSystemOrDisplayAsleep
        let kbID = keyboardID
        let targetB = vibeSanitizeFloat(userTargetBrightness, min: 0.0, max: 1.0, fallback: 0.5)
        ownsAnimation = false
        isActivelyModulating = false
        idleDimSuspendedByUs = false
        hasSettledIdle = true
        lastSentBrightness = -1.0
        lastHardwareSendTime = 0
        resetEnvelopesLocked()
        smoothOpticalOut = targetB
        _liveLevel = targetB
        clearSelfWriteRingLocked()
        os_unfair_lock_unlock(&lock)

        let needsCleanup: Bool = {
            guard avail, !mock, !asleep, clientObject != nil else { return false }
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

    func settleToUserBrightness() {
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        let owned = ownsAnimation
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let asleep = isSystemOrDisplayAsleep
        let kbID = keyboardID
        let wasModulating = isActivelyModulating
        let wasIdleDimSuspended = idleDimSuspendedByUs
        let targetB = vibeSanitizeFloat(userTargetBrightness, min: 0.0, max: 1.0)
        isActivelyModulating = false
        idleDimSuspendedByUs = false
        hasSettledIdle = true
        resetEnvelopesLocked()
        smoothOpticalOut = targetB
        _liveLevel = targetB
        if wasModulating || wasIdleDimSuspended {
            lastSentBrightness = targetB
            lastHardwareSendTime = CACurrentMediaTime()
            recordSelfWriteLocked(targetB, now: lastHardwareSendTime)
        }
        os_unfair_lock_unlock(&lock)

        guard owned, avail, !mock, !asleep else { return }
        guard wasModulating || wasIdleDimSuspended || readAutoBrightnessSuspendedUnsafe(keyboardID: kbID) else { return }
        performNativeMacOSHandbackLocked(
            restoreTarget: targetB,
            animated: true,
            forceImmediateALSSync: false,
            keyboardID: kbID
        )
    }

    private func resetEnvelopesLocked() {
        subEnvelope = 0
        midEnvelope = 0
        kickEnvelope = 0
        snareEnvelope = 0
        beatEnvelope = 0
        vocalEnvelope = 0
        cinemaLFEEnvelope = 0
        cinemaImpactEnvelope = 0
        bloomEnvelope = 0
        clapEnvelope = 0
        opticalPeakTracker = 0.42
        _liveDropBloom = 0
    }

    // MARK: - Full-Range Perceptual Optical Curve Helpers (Pure & Unit-Testable)

    static func activeMusicFloor(ceiling: Float, keepSoftBaseGlow: Bool, customFloorRatio: Float? = nil) -> Float {
        let c = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        if let ratio = customFloorRatio {
            let r = vibeSanitizeFloat(ratio, min: 0.0, max: 0.50)
            return min(c, c * r)
        }
        guard keepSoftBaseGlow, c > 0.01 else { return 0.0 }
        return min(0.28, c * 0.24)
    }

    static func perceptualBrightness(
        normalizedEnergy: Float,
        dropBloom: Float,
        ceiling: Float,
        keepSoftBaseGlow: Bool,
        gamma: Float = 1.38,
        customFloorRatio: Float? = nil
    ) -> Float {
        let c = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        guard c > 0.005 else { return 0.0 }

        let floorLvl = activeMusicFloor(ceiling: c, keepSoftBaseGlow: keepSoftBaseGlow, customFloorRatio: customFloorRatio)
        let e = vibeSanitizeFloat(normalizedEnergy, min: 0.0, max: 1.0)
        let bloom = vibeSanitizeFloat(dropBloom, min: 0.0, max: 1.0)
        let boosted = min(1.0, e * (1.0 + bloom * 0.24))
        let curved = powf(boosted, max(0.8, min(2.2, gamma)))
        let mapped = floorLvl + (c - floorLvl) * curved
        return vibeSanitizeFloat(mapped, min: 0.0, max: c)
    }

    // MARK: - Audio-Reactive Tick (Shared 100 Hz Single-Pass Frame from VibeLink / AudioAnalyzer)

    func processAudioTick(
        frame: TactileFrame,
        mode: KeyboardLightMode,
        ceiling: Float,
        keepSoftBaseGlow: Bool,
        dt: Float = 0.010,
        velvetFadeInGain: Float? = nil,
        studioPreset: StudioPresetConfig? = nil,
        ceilingRevision: UInt64? = nil
    ) {
        _ = evaluateAudioTick(
            frame: frame,
            mode: mode,
            ceiling: ceiling,
            keepSoftBaseGlow: keepSoftBaseGlow,
            dt: dt,
            velvetFadeInGain: velvetFadeInGain,
            studioPreset: studioPreset,
            ceilingRevision: ceilingRevision
        )
    }

    /// Deterministic evaluation hook returning `(brightness, xpcWritten, isTransient)` for Tier-3/Tier-5 tests.
    @discardableResult
    func evaluateAudioTickForTesting(
        frame: TactileFrame,
        mode: KeyboardLightMode,
        ceiling: Float,
        keepSoftBaseGlow: Bool,
        dt: Float = 0.010,
        velvetFadeInGain: Float? = nil,
        studioPreset: StudioPresetConfig? = nil,
        nowOverride: CFTimeInterval? = nil
    ) -> (brightness: Float, xpcWritten: Bool, isTransient: Bool) {
        evaluateAudioTick(
            frame: frame,
            mode: mode,
            ceiling: ceiling,
            keepSoftBaseGlow: keepSoftBaseGlow,
            dt: dt,
            velvetFadeInGain: velvetFadeInGain,
            studioPreset: studioPreset,
            ceilingRevision: nil,
            nowOverride: nowOverride
        )
    }

    private func evaluateAudioTick(
        frame: TactileFrame,
        mode: KeyboardLightMode,
        ceiling: Float,
        keepSoftBaseGlow: Bool,
        dt: Float,
        velvetFadeInGain: Float?,
        studioPreset: StudioPresetConfig?,
        ceilingRevision: UInt64?,
        nowOverride: CFTimeInterval? = nil
    ) -> (brightness: Float, xpcWritten: Bool, isTransient: Bool) {
        guard mode.needsAudioCapture || studioPreset != nil else {
            return (conjoinedBrightness, false, false)
        }

        let safeDt = vibeSafeDt(Double(dt))
        let requestedCeiling = vibeSanitizeFloat(ceiling, min: 0.0, max: 1.0)
        let now = nowOverride ?? CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let owned = ownsAnimation
        let asleep = isSystemOrDisplayAsleep
        let suppressed = ambientSuppressed
        let kbID = keyboardID
        let holdingUserDrag = now < userSliderHoldUntil

        // VL-2 fix: protect recent external F5/F6 or ALS changes from stale 100 Hz cached slider values,
        // while guaranteeing an explicit user slider drag (`lastSliderPushTime`) ALWAYS takes effect immediately!
        let externalWins = (now - lastExternalChangeTime) < 0.25 && lastExternalChangeTime > lastSliderPushTime
        if owned && !externalWins {
            userTargetBrightness = requestedCeiling
        }
        let safeCeiling = userTargetBrightness
        os_unfair_lock_unlock(&lock)

        guard avail, owned, !asleep else { return (safeCeiling, false, false) }
        if holdingUserDrag || suppressed {
            return (safeCeiling, false, false)
        }

        // VL-4 fix: When audio enters silence, smoothly glide UPWARD toward userTargetBrightness
        // (NEVER dip darker toward activeMusicFloor on pause before restoring!).
        if frame.isSilent || frame.isCalibratingMic || safeCeiling <= 0.005 {
            os_unfair_lock_lock(&lock)
            silenceElapsed = min(2.0, silenceElapsed + safeDt)
            if silenceElapsed >= 0.45 {
                internalFadeInProgress = 0.0
            }
            let dec85 = vibeDecay(safeDt, tau: 0.062)
            let dec80 = vibeDecay(safeDt, tau: 0.045)
            subEnvelope *= dec85
            midEnvelope *= dec85
            kickEnvelope *= dec80
            snareEnvelope *= dec80
            beatEnvelope *= dec80
            vocalEnvelope *= dec85
            cinemaLFEEnvelope *= dec85
            cinemaImpactEnvelope *= dec80
            bloomEnvelope *= vibeDecay(safeDt, tau: 0.068)
            clapEnvelope *= dec80

            // Never dip darker on pause: glide monotonically toward safeCeiling
            let restTarget = safeCeiling
            let glideAlpha = vibeAlpha(safeDt, tau: silenceElapsed >= 0.30 ? 0.11 : 0.18)
            smoothOpticalOut += (restTarget - smoothOpticalOut) * glideAlpha
            let outVal = vibeSanitizeFloat(smoothOpticalOut, min: 0.0, max: safeCeiling)
            let justSettled = (silenceElapsed >= 0.45) && abs(outVal - safeCeiling) < 0.012 && !hasSettledIdle
            if justSettled {
                smoothOpticalOut = safeCeiling
                hasSettledIdle = true
                isActivelyModulating = false
            }
            let stillGliding = !hasSettledIdle
            _liveLevel = justSettled ? safeCeiling : outVal
            _liveDropBloom = bloomEnvelope
            os_unfair_lock_unlock(&lock)

            var written = false
            if justSettled {
                finishIdleSettleToNativeALS(targetB: safeCeiling, keyboardID: kbID)
                written = true
            } else if stillGliding {
                written = writeAnimationBrightness(outVal, fadeMs: 55, keyboardID: kbID, force: false, isTransient: false, nowOverride: now)
            }
            return (justSettled ? safeCeiling : outVal, written, false)
        }

        let fSub         = vibeSanitizeFloat(frame.subBass, min: 0, max: 1)
        let fMid         = vibeSanitizeFloat(frame.midHarmony, min: 0, max: 1)
        let fKick        = vibeSanitizeFloat(frame.kickOnset, min: 0, max: 1)
        let fRhythm      = vibeSanitizeFloat(frame.rhythmOnset, min: 0, max: 1)
        let fSnare       = vibeSanitizeFloat(frame.snareFlux, min: 0, max: 1)
        let fVocal       = vibeSanitizeFloat(frame.vocalEnergy, min: 0, max: 1)
        let fSyll        = vibeSanitizeFloat(frame.syllableOnset, min: 0, max: 1)
        let fCinemaLFE   = vibeSanitizeFloat(frame.cinemaLFE, min: 0, max: 1)
        let fCinemaImp   = vibeSanitizeFloat(frame.cinemaImpact, min: 0, max: 1)
        let fDialogMask  = vibeSanitizeFloat(frame.cinemaDialogMask, min: 0, max: 1, fallback: 1)
        let fBloom       = vibeSanitizeFloat(frame.dropBloom, min: 0, max: 1)
        let fClap        = vibeSanitizeFloat(frame.clapOnset, min: 0, max: 1)
        let fRing        = vibeSanitizeFloat(frame.ringtoneEnergy, min: 0, max: 1)
        let fWidth       = vibeSanitizeFloat(frame.stereoWidth, min: 0, max: 1)
        let fWarmth      = vibeSanitizeFloat(frame.harmonicWarmth, min: 0, max: 1)
        let fVibrato     = vibeSanitizeFloat(frame.vibratoWave, min: -1, max: 1)
        let fRiser       = vibeSanitizeFloat(frame.riserTension, min: 0, max: 1)
        let fClimax      = vibeSanitizeFloat(frame.climaxLift, min: 0, max: 1)
        let fSatin       = vibeSanitizeFloat(frame.cymbalSatinTail, min: 0, max: 1)
        let fBPM         = vibeSanitizeDouble(frame.beatBPM, min: 0, max: 220, fallback: 0)

        os_unfair_lock_lock(&lock)
        guard ownsAnimation, !isSystemOrDisplayAsleep else {
            os_unfair_lock_unlock(&lock)
            return (safeCeiling, false, false)
        }
        silenceElapsed = 0
        hasSettledIdle = false
        isActivelyModulating = true

        // #37 Optical Velvet Fade-In (400 ms smooth modulation ramp out of silence)
        let fadeGain: Float
        if let extFade = velvetFadeInGain {
            fadeGain = vibeSanitizeFloat(extFade, min: 0, max: 1, fallback: 1)
        } else if internalFadeInProgress < 1.0 {
            internalFadeInProgress = min(1.0, internalFadeInProgress + safeDt / 0.400)
            let t = internalFadeInProgress
            fadeGain = t * t * (3.0 - 2.0 * t)
        } else {
            fadeGain = 1.0
        }

        // Responsive continuous-time optical envelopes (#93)
        subEnvelope += (fSub - subEnvelope) * vibeAlpha(safeDt, tau: fSub > subEnvelope ? 0.018 : 0.115)
        midEnvelope += (fMid - midEnvelope) * vibeAlpha(safeDt, tau: fMid > midEnvelope ? 0.024 : 0.135)

        if fKick > kickEnvelope { kickEnvelope = min(1.0, fKick) }
        else { kickEnvelope *= vibeDecay(safeDt, tau: 0.095) }

        let snareHit = max(fRhythm, fSnare)
        if snareHit > snareEnvelope { snareEnvelope = min(1.0, snareHit) }
        else { snareEnvelope *= vibeDecay(safeDt, tau: 0.068) }

        let downbeatBoost: Float = (frame.isDownbeat && frame.beatConfidence > 0.55) ? 1.12 : 1.0
        let beatHit = min(1.0, max(fKick * downbeatBoost, snareHit * 0.90))
        if beatHit > beatEnvelope { beatEnvelope = min(1.0, beatHit) }
        else { beatEnvelope *= vibeDecay(safeDt, tau: 0.125) }

        let vocTarget = max(fVocal, fSyll * 0.90)
        vocalEnvelope += (vocTarget - vocalEnvelope) * vibeAlpha(safeDt, tau: vocTarget > vocalEnvelope ? 0.020 : 0.140)

        let lfeTarget = powf(fCinemaLFE, 1.08)
        cinemaLFEEnvelope += (lfeTarget - cinemaLFEEnvelope) * vibeAlpha(safeDt, tau: lfeTarget > cinemaLFEEnvelope ? 0.020 : 0.120)
        if fCinemaImp > cinemaImpactEnvelope { cinemaImpactEnvelope = min(1.0, fCinemaImp) }
        else { cinemaImpactEnvelope *= vibeDecay(safeDt, tau: 0.080) }

        bloomEnvelope += (fBloom - bloomEnvelope) * vibeAlpha(safeDt, tau: fBloom > bloomEnvelope ? 0.016 : 0.420)

        if fClap > 0.25 && fClap > clapEnvelope { clapEnvelope = min(1.0, fClap) }
        else { clapEnvelope *= vibeDecay(safeDt, tau: 0.200) }

        // Auto Scene smooth crossfade (~0.35 s tau, zero jumps) driven by VibeIntelligence
        let vocalDominance = max(frame.scene.vocalFocusWeight, frame.scene.balladWeight * 0.85)
        let dropDominance = max(frame.scene.dropWeight, frame.scene.grooveWeight * 0.85)
        let autoTargetBlend: Float = (vocalDominance > dropDominance + 0.05) ? 1.0 : (dropDominance > vocalDominance + 0.05 ? 0.0 : 0.5)
        smoothAutoSceneBlend += (autoTargetBlend - smoothAutoSceneBlend) * vibeAlpha(safeDt, tau: 0.35)

        // #21 High-BPM (> 145 BPM) Anti-Flicker Eye Comfort
        let highBPMFactor: Float = fBPM > 145.0 ? min(1.0, Float((fBPM - 145.0) / 35.0)) : 0.0

        var rawDrive: Float
        var targetFadeMs: Int32
        var modeGamma: Float
        var customFloorRatio: Float? = nil
        var isTransientHit = false

        if fRing > 0.08 {
            rawDrive = min(1.0, fRing * 0.95 + frame.ringtoneOnset * 0.45)
            targetFadeMs = 22
            modeGamma = 1.30
            isTransientHit = frame.ringtoneOnset > 0.25
        } else if let rig = studioPreset {
            // Vibe Studio custom optical curve
            let subPart = subEnvelope * rig.subWeight * 0.85
            let snapPart = max(kickEnvelope, snareEnvelope) * rig.snapWeight * 0.95
            let vocPart = vocalEnvelope * rig.vocalWeight * 0.95
            let dropPart = bloomEnvelope * rig.dropBoost * 0.55
            rawDrive = min(1.25, max(subPart + snapPart * 0.55, vocPart) + dropPart + clapEnvelope * 0.85)
            targetFadeMs = (beatHit > 0.30) ? 16 : 30
            modeGamma = rig.lightContrastGamma
            customFloorRatio = rig.lightFloor
            isTransientHit = beatHit > 0.30 || fBloom > 0.35 || fClap > 0.25
        } else {
            switch mode {
            case .musicGlow:
                // Silky V4-grade full-range musical wave + subtle stereo/climax depth (0 ms snap strictly on Drop-Bloom / Live Mic claps!)
                let slowBody = subEnvelope * 0.56 + midEnvelope * 0.38 + fWidth * 0.10 + fSatin * 0.05
                let snareCrest = kickEnvelope * 0.40 + snareEnvelope * 0.24
                rawDrive = min(1.25, slowBody + snareCrest + fClimax * 0.10 + clapEnvelope * 0.85)
                targetFadeMs = (fBloom > 0.35 || fClap > 0.25) ? 16 : 26
                modeGamma = 1.38
                isTransientHit = fBloom > 0.35 || fClap > 0.25

            case .beatPulse:
                // Crisp kick & snare groove pulses snapping to 100% + #21 High-BPM eye-comfort slew
                let eyeSoft = 1.0 - highBPMFactor * 0.16
                rawDrive = min(1.28, beatEnvelope * 1.18 * eyeSoft + subEnvelope * 0.16 + clapEnvelope * 1.0)
                let fastMs: Int32 = Int32((12.0 + Double(highBPMFactor) * 10.0).rounded())
                targetFadeMs = beatHit > 0.22 ? fastMs : Int32((26.0 + Double(highBPMFactor) * 10.0).rounded())
                modeGamma = 1.24
                isTransientHit = beatHit > 0.22 || fBloom > 0.30 || fClap > 0.25

            case .cinemaGlow:
                // Whisper-calm during spoken dialogue; deep < 78 Hz LFE swells + sharp 100% action impacts
                let lfeWave = cinemaLFEEnvelope * 0.88
                let impactSnap = cinemaImpactEnvelope * 1.18
                let rawCinema = max(lfeWave, impactSnap) * fDialogMask
                rawDrive = min(1.25, rawCinema + clapEnvelope * 0.85)
                targetFadeMs = fCinemaImp > 0.26 ? 12 : 42
                modeGamma = 1.30
                // When Soft Base Glow is OFF, Cinema Glow holds a subtle 5% theater ember instead of hard pitch black
                if !keepSoftBaseGlow { customFloorRatio = 0.05 }
                isTransientHit = fCinemaImp > 0.26 || fClap > 0.25

            case .vocalGlow:
                // Center-isolated vocal contour + #36 ±8% silky Vibrato shimmer + #17 acoustic warmth (silky, zero flicker)
                let vibMod: Float = 1.0 + fVibrato * 0.08
                let melodicBed = max(midEnvelope * 0.32, fWarmth * 0.40)
                rawDrive = min(1.25, max(vocalEnvelope * 1.08 * vibMod, melodicBed) + clapEnvelope * 0.85)
                targetFadeMs = 32
                modeGamma = 1.35
                isTransientHit = fClap > 0.25

            case .autoScene:
                // Smooth zero-jump morph between Vocal Glow on quiet verses and Music/Beat Glow on drops
                let vibMod: Float = 1.0 + fVibrato * 0.08
                let vocalDrive = max(vocalEnvelope * 1.06 * vibMod, max(midEnvelope * 0.30, fWarmth * 0.40))
                let dropDrive = subEnvelope * 0.46 + beatEnvelope * 0.62 + snareEnvelope * 0.24 + fWidth * 0.10 + fClimax * 0.10
                rawDrive = min(1.26, dropDrive * (1.0 - smoothAutoSceneBlend) + vocalDrive * smoothAutoSceneBlend + clapEnvelope * 0.85)
                targetFadeMs = (beatHit > 0.34 && smoothAutoSceneBlend < 0.35) ? 16 : 28
                modeGamma = 1.35
                isTransientHit = (beatHit > 0.34 && smoothAutoSceneBlend < 0.35) || fBloom > 0.35 || fClap > 0.25

            case .calmBreath:
                rawDrive = 0
                targetFadeMs = 50
                modeGamma = 1.35
            }
        }

        // Pre-Drop Breath: narrow active drive ~18% on riser tension / pre-drop silence before exploding on Drop-Bloom
        if (frame.preDropSilence || fRiser > 0.48) && fBloom < 0.20 {
            let breathDip = frame.preDropSilence ? 0.22 : (fRiser - 0.45) * 0.30
            rawDrive *= max(0.75, 1.0 - breathDip)
        }

        // #98 Scene-aware opticalPeakTracker: V4-matched 0.36 floor on beats/drops (100% swing!), gentle 0.42 on pure ballads
        let sceneHeadroomFloor: Float = (frame.scene.balladWeight > 0.55 && frame.scene.dropWeight < 0.25) ? 0.42 : 0.36
        if rawDrive > opticalPeakTracker {
            opticalPeakTracker += (rawDrive - opticalPeakTracker) * vibeAlpha(safeDt, tau: 0.030)
        } else {
            opticalPeakTracker = max(sceneHeadroomFloor, opticalPeakTracker * vibeDecay(safeDt, tau: 2.85))
        }
        let normalizedEnergy = min(1.0, rawDrive / max(sceneHeadroomFloor, opticalPeakTracker))

        let rawTargetB = Self.perceptualBrightness(
            normalizedEnergy: normalizedEnergy,
            dropBloom: max(bloomEnvelope, fClimax * 0.45),
            ceiling: safeCeiling,
            keepSoftBaseGlow: keepSoftBaseGlow,
            gamma: modeGamma,
            customFloorRatio: customFloorRatio
        )

        // Blend from steady userTargetBrightness into modulated rawTargetB across Velvet Fade-In (#37)
        let targetBrightness = safeCeiling * (1.0 - fadeGain) + rawTargetB * fadeGain

        // #99 Zero-lag transient bypass strictly for punchy transient modes (Beat Pulse, Cinema impacts, Drop-Bloom);
        // Music Glow & Vocal Glow glide seamlessly with V4's silky 12 ms rise / 42 ms fall optical filter.
        let sharpOpticalJump = (mode == .beatPulse || mode == .cinemaGlow) && abs(targetBrightness - smoothOpticalOut) > (safeCeiling * 0.16)
        if isTransientHit && targetBrightness > smoothOpticalOut {
            smoothOpticalOut = targetBrightness
        } else {
            let riseTau: Float = 0.012 + highBPMFactor * 0.012
            let fallTau: Float = 0.042 + highBPMFactor * 0.018
            let outTau: Float = targetBrightness > smoothOpticalOut ? riseTau : fallTau
            smoothOpticalOut += (targetBrightness - smoothOpticalOut) * vibeAlpha(safeDt, tau: outTau)
        }
        let finalB = vibeSanitizeFloat(smoothOpticalOut, min: 0.0, max: safeCeiling)

        _liveLevel = finalB
        _liveDropBloom = bloomEnvelope
        os_unfair_lock_unlock(&lock)

        let written = writeAnimationBrightness(
            finalB,
            fadeMs: targetFadeMs,
            keyboardID: kbID,
            force: false,
            isTransient: isTransientHit || sharpOpticalJump,
            nowOverride: now
        )
        return (finalB, written, isTransientHit)
    }

    // MARK: - #105 / #85 Interactive Key Flash (Safe ALS Handback)

    /// Fires a one-shot tactile-synced keyboard flash (Draw 2.0 Drum Pads/Ripple or 4-Finger Tap wink),
    /// safely re-arming ownership if idle and automatically handing back native
    /// macOS ALS 0.55 s after the final pulse so `KeyboardBacklightABSuspend` never stays latched.
    func triggerInteractivePulse(intensity: Float, decayMs: Int = 140) {
        let safeInt = vibeSanitizeFloat(intensity, min: 0.05, max: 1.0)
        let safeDecay = max(40, min(500, decayMs))

        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let asleep = isSystemOrDisplayAsleep
        let suppressed = ambientSuppressed
        let wasOwning = ownsAnimation
        let rawUserTarget = userTargetBrightness
        let ceiling = max(0.35, rawUserTarget)
        let kbID = keyboardID
        os_unfair_lock_unlock(&lock)

        guard avail, !asleep, !suppressed else { return }
        if !wasOwning {
            beginOwnershipIfNeeded()
        }

        let peakVal = vibeSanitizeFloat(ceiling * (0.45 + 0.55 * safeInt), min: 0.0, max: 1.0)
        let restVal = vibeSanitizeFloat(rawUserTarget, min: 0.0, max: 1.0)

        os_unfair_lock_lock(&lock)
        interactivePulseGeneration &+= 1
        let gen = interactivePulseGeneration
        isActivelyModulating = true
        hasSettledIdle = false
        smoothOpticalOut = peakVal
        _liveLevel = peakVal
        os_unfair_lock_unlock(&lock)

        _ = writeAnimationBrightness(peakVal, fadeMs: 10, keyboardID: kbID, force: true, isTransient: true)

        pulseQueue.async { [weak self] in
            guard let self else { return }
            self.interactiveDecayWork?.cancel()
            self.interactiveSettleWork?.cancel()

            let decayWork = DispatchWorkItem { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.lock)
                let ok = (self.interactivePulseGeneration == gen) && !self.isSystemOrDisplayAsleep && self.ownsAnimation
                os_unfair_lock_unlock(&self.lock)
                guard ok else { return }
                _ = self.writeAnimationBrightness(restVal, fadeMs: Int32(safeDecay), keyboardID: kbID, force: true, isTransient: false)
            }
            self.interactiveDecayWork = decayWork
            self.pulseQueue.asyncAfter(deadline: .now() + .milliseconds(35), execute: decayWork)

            // Hand back native ALS cleanly 0.55 s after the last interactive pulse when not in continuous music
            let settleWork = DispatchWorkItem { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.lock)
                let stillSameGen = (self.interactivePulseGeneration == gen) && !self.breathRunning && !self.isSystemOrDisplayAsleep
                if stillSameGen {
                    self.isActivelyModulating = false
                    self.hasSettledIdle = true
                    self._liveLevel = restVal
                }
                os_unfair_lock_unlock(&self.lock)
                guard stillSameGen else { return }
                self.finishIdleSettleToNativeALS(targetB: restVal, keyboardID: kbID)
            }
            self.interactiveSettleWork = settleWork
            self.pulseQueue.asyncAfter(deadline: .now() + .milliseconds(550), execute: settleWork)
        }
    }

    // MARK: - Calm Breath Mode (Zero Audio Capture, ~5.6 s Cosine Breathing Wave)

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
        let asleep = isSystemOrDisplayAsleep
        let alreadyRunning = breathRunning
        if avail && !asleep && !alreadyRunning {
            breathRunning = true
            isActivelyModulating = true
            hasSettledIdle = false
            breathStartTime = CACurrentMediaTime()
        }
        os_unfair_lock_unlock(&lock)

        guard avail, !asleep, !alreadyRunning else { return }

        breathQueue.async { [weak self] in
            guard let self else { return }
            // VL-1: re-verify sleep state inside breathQueue before installing timer
            os_unfair_lock_lock(&self.lock)
            let ok = self.breathRunning && !self.isSystemOrDisplayAsleep && self.ownsAnimation
            os_unfair_lock_unlock(&self.lock)
            guard ok else { return }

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
        // VL-1: strict `!isSystemOrDisplayAsleep` guard
        guard breathRunning, hardwareAvailable, ownsAnimation, !ambientSuppressed, !isSystemOrDisplayAsleep else {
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

        _ = writeAnimationBrightness(val, fadeMs: 50, keyboardID: kbID, force: false, isTransient: false)
        onCalmBreathTelemetry?(val)
    }

    // MARK: - Non-Blocking Onboarding Keyboard Glow Preview (Zero usleep #118, VL-5)

    func cancelPendingPulsesAndPreview() {
        os_unfair_lock_lock(&lock)
        previewGeneration &+= 1
        interactivePulseGeneration &+= 1
        os_unfair_lock_unlock(&lock)

        pulseQueue.async { [weak self] in
            self?.interactiveDecayWork?.cancel()
            self?.interactiveDecayWork = nil
            self?.interactiveSettleWork?.cancel()
            self?.interactiveSettleWork = nil
        }
    }

    func playWelcomeGlowPreview() {
        os_unfair_lock_lock(&lock)
        let avail = hardwareAvailable
        let mock = mockHardwareMode
        let alreadyOwned = ownsAnimation
        let asleep = isSystemOrDisplayAsleep
        let kbID = keyboardID
        previewGeneration &+= 1
        let gen = previewGeneration
        os_unfair_lock_unlock(&lock)

        guard avail, !mock, !alreadyOwned, !asleep, clientObject != nil else { return }

        let origB = readCurrentHardwareBrightness() ?? 0.50

        func runStep(_ target: Float, delayMs: Int) {
            pulseQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                guard let self, let obj = self.clientObject else { return }
                self.hardwareLock.lock()
                defer { self.hardwareLock.unlock() }
                os_unfair_lock_lock(&self.lock)
                let ok = (self.previewGeneration == gen) && !self.ownsAnimation && !self.isSystemOrDisplayAsleep
                if ok { self.recordSelfWriteLocked(target, now: CACurrentMediaTime()) }
                os_unfair_lock_unlock(&self.lock)
                guard ok else { return }
                if let sSusp = self.selSuspendIdleDimming, let fSusp = self.impSuspendIdleDimming {
                    _ = fSusp(obj, sSusp, true, kbID)
                }
                if let sFade = self.selSetBrightnessFade, let fFade = self.impSetBrightnessFade {
                    _ = fFade(obj, sFade, target, 220, false, kbID)
                }
            }
        }

        runStep(1.0, delayMs: 0)
        runStep(max(0.10, origB * 0.35), delayMs: 280)
        runStep(origB, delayMs: 540)

        pulseQueue.asyncAfter(deadline: .now() + .milliseconds(780)) { [weak self] in
            guard let self else { return }
            self.hardwareLock.lock()
            defer { self.hardwareLock.unlock() }
            os_unfair_lock_lock(&self.lock)
            let ok = (self.previewGeneration == gen) && !self.ownsAnimation && !self.isSystemOrDisplayAsleep
            if ok { self.clearSelfWriteRingLocked() }
            os_unfair_lock_unlock(&self.lock)
            guard ok else { return }
            self.performNativeMacOSHandbackLocked(
                restoreTarget: origB,
                animated: false,
                forceImmediateALSSync: true,
                keyboardID: kbID
            )
        }
    }

    // MARK: - Idle Silence ALS Release & Hardware-Interpolated XPC Writer (Section 3.0.B #3)

    private func finishIdleSettleToNativeALS(targetB: Float, keyboardID kbID: UInt64) {
        let clamped = vibeSanitizeFloat(targetB, min: 0.0, max: 1.0)
        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        // VL-1: strict `!isSystemOrDisplayAsleep` guard
        let stillOwnedIdle = ownsAnimation && hasSettledIdle && !isActivelyModulating && !isSystemOrDisplayAsleep
        let mock = mockHardwareMode
        if stillOwnedIdle {
            idleDimSuspendedByUs = false
            lastSentBrightness = clamped
            lastHardwareSendTime = CACurrentMediaTime()
            recordSelfWriteLocked(clamped, now: lastHardwareSendTime)
        }
        os_unfair_lock_unlock(&lock)

        guard stillOwnedIdle, !mock else { return }
        performNativeMacOSHandbackLocked(
            restoreTarget: clamped,
            animated: true,
            forceImmediateALSSync: false,
            keyboardID: kbID
        )
    }

    /// Hardware-interpolated XPC writer (Section 3.0.B #3 + VL-1):
    /// - Fires **instantly (0 ms)** on beat transients, claps, Drop-Bloom, and Cinema impacts.
    /// - Coalesces slow swells to ~30 ms intervals matching corebrightnessd's own hardware PWM ramp
    ///   (~55% fewer cross-process XPC wakeups with zero visible loss).
    /// - Re-verifies `ownsAnimation && hardwareAvailable && !ambientSuppressed && !isSystemOrDisplayAsleep`
    ///   INSIDE `hardwareLock` so zero stale frames can ever leak into sleep or teardown.
    @discardableResult
    private func writeAnimationBrightness(
        _ value: Float,
        fadeMs: Int32,
        keyboardID kbID: UInt64,
        force: Bool,
        isTransient: Bool,
        nowOverride: CFTimeInterval? = nil
    ) -> Bool {
        let clamped = vibeSanitizeFloat(value, min: 0.0, max: 1.0)
        let now = nowOverride ?? CACurrentMediaTime()

        hardwareLock.lock()
        defer { hardwareLock.unlock() }

        os_unfair_lock_lock(&lock)
        guard ownsAnimation, hardwareAvailable, !ambientSuppressed, !isSystemOrDisplayAsleep else {
            os_unfair_lock_unlock(&lock)
            return false
        }
        let mock = mockHardwareMode
        let mockHook = onMockHardwareWrite
        let delta = abs(clamped - lastSentBrightness)
        let dtSinceSend = now - lastHardwareSendTime

        // Section 3.0.B #3: 0 ms bypass on transients vs ~26 ms fluid hardware-interpolated coalescing on swells
        let minInterval: CFTimeInterval = isTransient ? 0.008 : 0.026
        let minDelta: Float = isTransient ? 0.006 : 0.009
        let shouldSend = force || lastSentBrightness < 0 || (isTransient && delta >= minDelta) || (delta >= minDelta && dtSinceSend >= minInterval)
        let needSuspendIdle = shouldSend && !idleDimSuspendedByUs
        if shouldSend {
            lastSentBrightness = clamped
            lastHardwareSendTime = now
            recordSelfWriteLocked(clamped, now: now)
            if needSuspendIdle {
                idleDimSuspendedByUs = true
            }
        } else {
            xpcCoalescedSkips &+= 1
        }
        os_unfair_lock_unlock(&lock)

        guard shouldSend else { return false }
        let effectiveFade = isTransient ? max(0, min(500, fadeMs)) : max(28, min(500, fadeMs))
        let xpcStart = CACurrentMediaTime()
        if mock {
            mockHook?(clamped, effectiveFade, isTransient)
        } else {
            guard let obj = clientObject else { return false }
            if needSuspendIdle, let sSusp = selSuspendIdleDimming, let fSusp = impSuspendIdleDimming {
                _ = fSusp(obj, sSusp, true, kbID)
            }
            if let sFade = selSetBrightnessFade, let fFade = impSetBrightnessFade {
                _ = fFade(obj, sFade, clamped, effectiveFade, false, kbID)
            } else if let sSet = selSetBrightness, let fSet = impSetBrightness {
                _ = fSet(obj, sSet, clamped, kbID)
            }
        }
        let xpcElapsedMs = max(0, (CACurrentMediaTime() - xpcStart) * 1000.0)
        os_unfair_lock_lock(&lock)
        xpcWriteCount &+= 1
        if isTransient { transientSnapCount &+= 1 }
        lastFadeMsSent = effectiveFade
        lastXPCWriteMs = xpcElapsedMs
        xpcTimestamps[xpcTimestampCursor] = now
        xpcTimestampCursor = (xpcTimestampCursor + 1) % xpcTimestamps.count
        if xpcTimestampFilled < xpcTimestamps.count { xpcTimestampFilled += 1 }
        os_unfair_lock_unlock(&lock)
        return true
    }
}
