// DrawModeEngine.swift
// VibePAD V5 — Draw Mode 2.0, 4-Finger Tap, #115 Knurled Scroller & #123 Multitouch Router
//
// Modularized extension on VibeEngine:
// - Unified Multitouch subscription predicate:
//     shouldListen = drawModeActive || fourFingerTapEnabled || scrollerHapticsEnabled
// - #123 Active-Trackpad Routing: dynamically switches motor to whichever Force Touch trackpad
//   (built-in or external Magic Trackpad) receives contact frames.
// - Draw Mode 2.0 (5 silent 60–215 Hz textures; Strings migrated -> Drum Pads):
//     .regular (2D X+Y), .microClicks (2D X+Y, < 1 ms event-driven), .elastic (generation-guarded VE-3),
//     .drumPads (4 silent quadrants fired < 1 ms on touchdown + Vibe Link key flash #105),
//     .ripple (concentric decaying pulse train on tap & drag + Vibe Link key flash #105).
// - #104 Event-driven < 1 ms Drum Pads / Micro-Clicks + 250 ms 0% CPU idle timer auto-sleep.
// - #74 Sensor-normalized touch pressure across built-in & Magic Trackpad hardware.
// - VE-4 Staggered 4-Finger Tap fix (0.34 s window starts when contact count rises >= 2).
// - #115 Real-Life Material Scroller (Knurled Steel Watch Crown) silent during active music beats.

import AppKit
import CoreFoundation
import Foundation
import QuartzCore

extension VibeEngine {

    // MARK: - Unified Multitouch Subscription Controls

    func setFourFingerTapEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        let changed = (fourFingerTapEnabled != enabled)
        fourFingerTapEnabled = enabled
        resetTapGestureLocked()
        os_unfair_lock_unlock(&lock)
        guard changed else { return }
        reconcileMultitouchSubscription()
    }

    func setScrollerHapticsEnabled(_ enabled: Bool, intensity: Float? = nil) {
        os_unfair_lock_lock(&lock)
        let changed = (scrollerHapticsEnabled != enabled)
        scrollerHapticsEnabled = enabled
        if let intensity { scrollerIntensity = vibeSanitizeFloat(intensity, min: 0, max: 1, fallback: 0.72) }
        if !enabled {
            scrollTwoFingerActive = false
            scrollCoastActive = false
            scrollAccumY = 0
        }
        os_unfair_lock_unlock(&lock)
        guard changed else { return }
        reconcileMultitouchSubscription()
    }

    func setScrollerIntensity(_ intensity: Float) {
        os_unfair_lock_lock(&lock)
        scrollerIntensity = vibeSanitizeFloat(intensity, min: 0, max: 1, fallback: 0.72)
        os_unfair_lock_unlock(&lock)
    }

    func resetTapGestureLocked() {
        tapGestureActive = false
        tapWindowStarted = false
        tapInvalidated = false
        tapStartTime = 0
        tapMaxFingers = 0
        for i in 0..<tapAnchors.count { tapAnchors[i] = TapAnchorSlot() }
    }

    func reconcileMultitouchSubscription() {
        os_unfair_lock_lock(&lock)
        let shouldListen = drawModeActive || fourFingerTapEnabled || scrollerHapticsEnabled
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

    func registerMultitouchCallbacks() {
        guard let mtRegisterCallback, let mtDeviceStart, let mtCreateList else { return }

        os_unfair_lock_lock(&lock)
        let alreadyRegistered = mtCallbacksRegistered
        os_unfair_lock_unlock(&lock)
        guard !alreadyRegistered else { return }

        // VE-2 & #123: refresh MT device list & attach to ALL connected Force Touch trackpads
        guard let list = mtCreateList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else { return }
        os_unfair_lock_lock(&lock)
        deviceList = list
        os_unfair_lock_unlock(&lock)

        var matched: [UnsafeMutableRawPointer] = []
        for idx in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, idx) else { continue }
            matched.append(UnsafeMutableRawPointer(mutating: raw))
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

    func unregisterMultitouchCallbacks() {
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

    // MARK: - Draw Mode 2.0 Lifecycle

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
        drawSessionGen &+= 1 // VE-3 fresh session token
        drawIntensity = vibeSanitizeFloat(intensity, min: 0.0, max: 1.0)
        drawTexture = texture
        drawStrokeDistance = 0
        drawClickDistanceAccum = 0
        drawElasticAccum = 0
        pendingElasticSnap = 0
        activePadIndex = -1
        activePadDecayUntil = 0
        for i in 0..<padVoiceGens.count { padVoiceGens[i] &+= 1 }
        rippleEnergy = 0
        ripplePhase = 0
        lastRipplePulseTime = 0
        rippleOriginTime = 0
        rippleOriginHz = 112.0
        rippleBaseStrength = 0
        rippleNextRingIndex = 99
        drawRippleDragAccum = 0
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

        if !isAvailable { _ = openMotor() }
        reconcileMultitouchSubscription()
        installDrawPointerFallbackMonitors()
    }

    func stopDrawMode() {
        os_unfair_lock_lock(&lock)
        let wasActive = drawModeActive
        drawModeActive = false
        drawSessionGen &+= 1 // VE-3 immediately invalidates any in-flight Elastic snap or timer tick!
        pointerPressed = false
        pointerPressedAt = 0
        duckGain = 1.0
        duckUntilTime = 0
        pendingElasticSnap = 0
        activePadIndex = -1
        for i in 0..<padVoiceGens.count { padVoiceGens[i] &+= 1 }
        rippleEnergy = 0
        rippleNextRingIndex = 99
        drawRippleDragAccum = 0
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

    // MARK: - Pure Parameter & Quadrant Helpers (Unit-Testable)

    static func elasticParameters(forStretch stretch: Float) -> (hz: Double, interval: Double, rawStrength: Float) {
        let s = vibeSanitizeFloat(stretch, min: 0.0, max: 1.0)
        let hz = 76.0 + Double(s) * 124.0
        let interval = 0.036 - Double(s) * 0.023
        let strength = min(1.0, 0.36 + s * 0.60)
        return (hz, interval, strength)
    }

    /// Isolated tactile stage for a Draw Mode 2.0 Drum Pad voice chain (Kick / Snare / Tom / Hat).
    struct DrumPadVoiceStage: Sendable {
        let delayMs: Int
        let tones: [(hz: Double, amp: Double)]
        let durationMs: Double
        let levelScale: Float
    }

    /// Returns the isolated multi-stage tactile voice chain for a Drum Pad quadrant:
    /// - `0` (BL): Isolated 808 Kick chain (`0 ms` tight beater attack -> `+15 ms` warm 64 Hz critically damped sub decay)
    /// - `1` (BR): Isolated Snare chain (`0 ms` crisp 188 Hz head crack -> `+12 ms` 172 Hz critically damped wire tail)
    /// - `2` (TL): Resonant Sub Tom (`106 + 72 Hz`, `15 ms`)
    /// - `3` (TR): Tight Closed Hi-Hat (`206 + 132 Hz`, `6.5 ms`)
    static func drumPadVoiceChain(forPadIndex padIndex: Int) -> [DrumPadVoiceStage] {
        switch padIndex {
        case 0:
            return [
                DrumPadVoiceStage(delayMs: 0,  tones: [(hz: 112.0, amp: 0.56), (hz: 66.0, amp: 0.44)], durationMs: 13.0, levelScale: 1.00),
                DrumPadVoiceStage(delayMs: 15, tones: [(hz: 64.0,  amp: 0.84), (hz: 96.0, amp: 0.16)], durationMs: 17.5, levelScale: 0.78)
            ]
        case 1:
            return [
                DrumPadVoiceStage(delayMs: 0,  tones: [(hz: 188.0, amp: 0.68), (hz: 108.0, amp: 0.32)], durationMs: 9.5,  levelScale: 1.00),
                DrumPadVoiceStage(delayMs: 12, tones: [(hz: 172.0, amp: 0.76), (hz: 118.0, amp: 0.24)], durationMs: 8.5,  levelScale: 0.54)
            ]
        case 2:
            return [
                DrumPadVoiceStage(delayMs: 0,  tones: [(hz: 106.0, amp: 0.74), (hz: 72.0, amp: 0.26)],  durationMs: 15.0, levelScale: 1.00)
            ]
        default:
            return [
                DrumPadVoiceStage(delayMs: 0,  tones: [(hz: 206.0, amp: 0.80), (hz: 132.0, amp: 0.20)], durationMs: 6.5,  levelScale: 1.00)
            ]
        }
    }

    /// Pure critically damped concentric Ripple wave model (`0...4`, 5 expanding rings then dead silent).
    /// Expanding dispersion intervals (`0, 58, 128, 212, 310 ms`), exponential critical damping (`exp(-0.56 * k)`),
    /// and gentle outward frequency cooling (`originHz * exp(-0.20 * k)`).
    static func rippleRingSpec(
        ringIndex: Int,
        originHz: Double,
        baseStrength: Float
    ) -> (delayMs: Int, hz: Double, subHz: Double, durationMs: Double, strength: Float)? {
        let offsetsMs = [0, 58, 128, 212, 310]
        guard ringIndex >= 0 && ringIndex < offsetsMs.count else { return nil }
        let safeOrigin = vibeSanitizeDouble(originHz, min: 64.0, max: 204.0, fallback: 128.0)
        let safeBase = vibeSanitizeFloat(baseStrength, min: 0.0, max: 1.0)
        let dampedStrength = safeBase * expf(-Float(ringIndex) * 0.56)
        guard dampedStrength >= 0.045 else { return nil }
        let ringHz = max(62.0, min(210.0, safeOrigin * exp(-Double(ringIndex) * 0.20)))
        let subHz = max(60.0, ringHz * 0.58)
        let durMs = min(15.0, 11.5 + Double(ringIndex) * 0.75)
        return (offsetsMs[ringIndex], ringHz, subHz, durMs, dampedStrength)
    }

    /// Maps normalized `(x, y)` touch coordinates to one of the 4 Drum Pad quadrants:
    /// `0` = BL 808 Kick, `1` = BR Snare, `2` = TL Sub Tom, `3` = TR Hi-Hat.
    static func drumPadSpec(x: Float, y: Float) -> (padIndex: Int, tones: [(hz: Double, amp: Double)], durationMs: Double, baseStrength: Float) {
        let nx = vibeSanitizeFloat(x, min: 0, max: 1, fallback: 0.5)
        let ny = vibeSanitizeFloat(y, min: 0, max: 1, fallback: 0.5)
        if ny < 0.5 {
            if nx < 0.5 {
                // 0: Bottom-Left — Deep 808 Kick (isolated 2-stage beater + 64 Hz sub chain)
                return (0, [(hz: 68.0, amp: 0.76), (hz: 112.0, amp: 0.24)], 18.0, 0.88)
            } else {
                // 1: Bottom-Right — Crisp Snare (isolated 2-stage 188 Hz crack + 172 Hz wire decay)
                return (1, [(hz: 188.0, amp: 0.68), (hz: 108.0, amp: 0.32)], 12.0, 0.82)
            }
        } else {
            if nx < 0.5 {
                // 2: Top-Left — Sub Tom (106 Hz + 72 Hz, 15 ms)
                return (2, [(hz: 106.0, amp: 0.74), (hz: 72.0, amp: 0.26)], 15.0, 0.80)
            } else {
                // 3: Top-Right — Tight Hi-Hat Tick (206 Hz + 132 Hz, 6.5 ms)
                return (3, [(hz: 206.0, amp: 0.80), (hz: 132.0, amp: 0.20)], 6.5, 0.72)
            }
        }
    }

    // MARK: - Pointer Fallback Monitors (Only Active When Multitouch Frames Absent)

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
        guard drawModeActive else { os_unfair_lock_unlock(&lock); return }
        if (now - lastMTFrameTime) < 0.35 { os_unfair_lock_unlock(&lock); return }
        if event.type == .leftMouseUp {
            pointerDrawSpeed = 0; lastPointerDrawLoc = nil
            os_unfair_lock_unlock(&lock); return
        }
        let loc = NSEvent.mouseLocation
        let frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let newNormX = Float(max(0.0, min(1.0, loc.x / max(1.0, frame.width))))
        let newNormY = Float(max(0.0, min(1.0, loc.y / max(1.0, frame.height))))
        if let prev = lastPointerDrawLoc {
            let dt = max(0.004, min(0.12, now - lastPointerDrawTime))
            let dist = hypot(Double(loc.x - prev.x), Double(loc.y - prev.y))
            let speed = Float(dist / (max(1.0, frame.width) * 0.35) / dt)
            pointerDrawSpeed = min(4.0, speed)
            if speed > 0.025 { drawLastActivityTime = now }
        }
        pointerDrawNormX = newNormX
        pointerDrawNormY = newNormY
        lastPointerDrawLoc = loc
        lastPointerDrawTime = now
        let needWake = !drawTimerRunning && pointerDrawSpeed > 0.025
        os_unfair_lock_unlock(&lock)
        if needWake { wakeDrawTimer() }
    }

    // MARK: - 125 Hz Multitouch Ingestion (Draw 2.0 + 4-Finger Tap + #115 Scroller + #123 Routing + #125 Games)

    func ingestMultitouchFrame(device: UnsafeMutableRawPointer?, data: UnsafeMutableRawPointer?, count: Int) {
        let now = CACurrentMediaTime()

        // #123 Active-Trackpad Routing: switch motor seamlessly if user touches a different Force Touch trackpad
        if let device, count > 0, let mtGetID {
            var devID: UInt64 = 0
            if mtGetID(device, &devID) == 0 && devID != 0 {
                os_unfair_lock_lock(&lock)
                let needsSwitch = (motorDeviceID != 0 && devID != motorDeviceID)
                os_unfair_lock_unlock(&lock)
                if needsSwitch {
                    let targetDevID = devID
                    macHapticQueue.async { [weak self] in
                        _ = self?.openMotor(preferredDeviceID: targetDevID, forceReopen: true)
                    }
                }
            }
        }

        os_unfair_lock_lock(&lock)
        let inDraw = drawModeActive
        let checkTap = !inDraw && fourFingerTapEnabled
        let checkScroll = !inDraw && scrollerHapticsEnabled && !isMusicActivelyPlaying
        guard inDraw || checkTap || checkScroll else {
            os_unfair_lock_unlock(&lock)
            return
        }

        // Branch A: 4-Finger Tap (VE-4 staggered window fix) + #115 Real-Life Material Scroller
        if !inDraw {
            var activeContacts = 0
            var centroidY: Float = 0
            if let data, count > 0 {
                let limit = min(count, 16)
                for i in 0..<limit {
                    let rec = data.advanced(by: i * 96)
                    let state = rec.load(fromByteOffset: 20, as: Int32.self)
                    guard (3...5).contains(state) else { continue }

                    activeContacts += 1
                    let ident = rec.load(fromByteOffset: 16, as: Int32.self)
                    let nx    = vibeSanitizeFloat(rec.load(fromByteOffset: 32, as: Float.self), min: 0, max: 1)
                    let ny    = vibeSanitizeFloat(rec.load(fromByteOffset: 36, as: Float.self), min: 0, max: 1)
                    centroidY += ny

                    if checkTap {
                        if !tapGestureActive {
                            tapGestureActive = true
                            tapWindowStarted = false
                            tapInvalidated = pointerPressed
                            tapStartTime = now
                            tapMaxFingers = 0
                            for a in 0..<tapAnchors.count { tapAnchors[a] = TapAnchorSlot() }
                        }

                        var matchedIdx = -1
                        var freeIdx = -1
                        for a in 0..<tapAnchors.count {
                            if tapAnchors[a].used && tapAnchors[a].identifier == ident {
                                matchedIdx = a; break
                            } else if !tapAnchors[a].used && freeIdx == -1 {
                                freeIdx = a
                            }
                        }
                        if matchedIdx >= 0 {
                            let dx = nx - tapAnchors[matchedIdx].startX
                            let dy = ny - tapAnchors[matchedIdx].startY
                            if (dx * dx + dy * dy) > (0.065 * 0.065) { tapInvalidated = true }
                        } else if freeIdx >= 0 {
                            tapAnchors[freeIdx] = TapAnchorSlot(used: true, identifier: ident, startX: nx, startY: ny)
                        }
                    }
                }
            }

            // VE-4: start the strict <= 0.34 s hold timer once >= 2 fingers touch down (staggered touchdown fix!)
            var shouldFireFourFingerTap = false
            if checkTap {
                if activeContacts > 0 {
                    if activeContacts >= 2 && !tapWindowStarted {
                        tapWindowStarted = true
                        tapStartTime = now
                    }
                    if activeContacts > tapMaxFingers { tapMaxFingers = activeContacts }
                    if activeContacts > 4 || (tapWindowStarted && (now - tapStartTime) > 0.34) {
                        tapInvalidated = true
                    }
                } else if tapGestureActive {
                    let elapsed = now - tapStartTime
                    if !tapInvalidated && tapWindowStarted && tapMaxFingers == 4 &&
                       elapsed >= 0.015 && elapsed <= 0.34 && (now - tapLastFireTime) > 0.45 {
                        tapLastFireTime = now
                        shouldFireFourFingerTap = true
                    }
                    resetTapGestureLocked()
                }
            }

            // #115 Real-Life Material Scroller (Knurled Steel Watch Crown): 2-finger vertical scroll detents
            var fireScrollVelocity: Float? = nil
            var scrollInt: Float = scrollerIntensity
            if checkScroll {
                if activeContacts == 2 {
                    let avgY = centroidY * 0.5
                    if scrollTwoFingerActive {
                        let dt = max(0.004, min(0.08, now - scrollLastTime))
                        let dy = abs(avgY - scrollPrevCentroidY)
                        let vel = min(3.5, dy / Float(dt))
                        scrollVelocityEMA = scrollVelocityEMA * 0.55 + vel * 0.45
                        scrollAccumY += dy
                        // ~3.8 mm physical notch on MacBook trackpad (~0.038 normalized height)
                        let notchStep: Float = 0.038
                        if scrollAccumY >= notchStep && (now - scrollLastDetentTime) >= 0.022 {
                            scrollAccumY = scrollAccumY.truncatingRemainder(dividingBy: notchStep)
                            scrollLastDetentTime = now
                            fireScrollVelocity = min(1.0, scrollVelocityEMA / 1.8)
                        }
                    } else {
                        scrollTwoFingerActive = true
                        scrollAccumY = 0
                        scrollVelocityEMA = 0
                    }
                    scrollPrevCentroidY = avgY
                    scrollLastTime = now
                } else {
                    scrollTwoFingerActive = false
                    scrollAccumY = 0
                }
                scrollInt = scrollerIntensity
            }

            os_unfair_lock_unlock(&lock)

            if shouldFireFourFingerTap {
                DispatchQueue.main.async { [weak self] in self?.onFourFingerTap?() }
            }
            if let vel = fireScrollVelocity {
                playMacHaptic(.scrollDetent(velocity: vel), intensity: scrollInt)
            }
            return
        }

        // Branch B: Multi-Finger Draw Mode 2.0 Contact Ingestion (#104 < 1 ms Event-Driven Drum Pads & Micro-Clicks)
        lastMTFrameTime = now
        let currentTexture = drawTexture
        let curIntensity = drawIntensity
        let curPtr = motorPointer
        let curMock = mockHardwareMode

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
        let curSessionGen = drawSessionGen
        var immediatePadHits: [(padIdx: Int, voiceGen: UInt64, level: Float, lightIntensity: Float)] = []
        var immediateRippleTap: (hz: Double, subHz: Double, ms: Double, level: Float, lightIntensity: Float)? = nil
        var immediateMicroClick: (hz: Double, level: Float)? = nil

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
                let rawSz = vibeSanitizeFloat(rec.load(fromByteOffset: 48, as: Float.self), min: 0, max: 10)

                // #74 Sensor-Normalized Draw Pressure across MacBook Force Touch & external Magic Trackpads
                if rawSz > 0.25 {
                    avgSensorSizeBaseline += (rawSz - avgSensorSizeBaseline) * 0.015
                }
                let normPressure = min(1.0, max(0.0, rawSz / max(0.8, avgSensorSizeBaseline * 1.45)))

                var slotIdx = -1
                var freeIdx = -1
                for s in 0..<fingerSlots.count {
                    if fingerSlots[s].active && fingerSlots[s].identifier == ident {
                        slotIdx = s; break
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
                    let stepD = hypotf(nx - slot.x, ny - slot.y)
                    let deltaSpeed = stepD / Float(dt)
                    let hwVel = hypotf(vx, vy)
                    computedSpeed = min(5.0, max(deltaSpeed, hwVel * 0.65))
                    slot.prevX = slot.x; slot.prevY = slot.y

                    if currentTexture == .elastic {
                        let stretch = min(1.0, hypotf(nx - slot.anchorX, ny - slot.anchorY) / 0.42)
                        if stretch > slot.maxStretch { slot.maxStretch = stretch }
                    } else if currentTexture == .microClicks && curIntensity > 0.005 {
                        // #104 < 1 ms event-driven Micro-Clicks right on 125 Hz MT arrival (2D X+Y expression)
                        drawClickDistanceAccum += Double(stepD)
                        let interval = 0.028
                        if drawClickDistanceAccum >= interval {
                            drawClickDistanceAccum.formTruncatingRemainder(dividingBy: interval)
                            let yHz = 160.0 + Double(ny) * 44.0 + Double(nx - 0.5) * 14.0
                            let spdNorm = min(1.0, powf(computedSpeed / 1.8, 0.72))
                            let lvl = applyPerceptualCurve(rawStrength: min(1.0, 0.54 + spdNorm * 0.40), transientEnergy: 1.0, presetCap: 0.84, userIntensity: curIntensity, envelopeGain: 1.0)
                            if lvl >= 0.03 { immediateMicroClick = (min(212.0, max(150.0, yHz)), lvl) }
                        }
                    }
                } else {
                    // Fresh finger touchdown!
                    computedSpeed = min(2.0, hypotf(vx, vy) * 0.65)
                    slot.prevX = nx; slot.prevY = ny
                    slot.anchorX = nx; slot.anchorY = ny
                    slot.maxStretch = 0

                    // #104 < 1 ms Event-Driven Isolated Drum Pad Voice Chains (multi-finger simultaneous Kick + Snare safe!)
                    if currentTexture == .drumPads && curIntensity > 0.005 {
                        let spec = Self.drumPadSpec(x: nx, y: ny)
                        let dyn = min(1.0, spec.baseStrength * (0.68 + 0.32 * max(normPressure, min(1.0, computedSpeed * 0.8))))
                        let lvl = applyPerceptualCurve(rawStrength: dyn, transientEnergy: 1.0, presetCap: 0.88, userIntensity: curIntensity, envelopeGain: 1.0)
                        if lvl >= 0.03 {
                            activePadIndex = spec.padIndex
                            activePadDecayUntil = now + 0.18
                            padVoiceGens[spec.padIndex] &+= 1
                            let vGen = padVoiceGens[spec.padIndex]
                            immediatePadHits.append((spec.padIndex, vGen, lvl, min(1.0, lvl / 0.86)))
                        }
                    } else if currentTexture == .ripple && curIntensity > 0.005 {
                        let yHz = 78.0 + Double(ny) * 114.0
                        let dyn = min(1.0, 0.60 + normPressure * 0.36)
                        rippleOriginTime = now
                        rippleOriginHz = yHz
                        rippleBaseStrength = dyn
                        rippleNextRingIndex = 1
                        rippleEnergy = dyn
                        ripplePhase = 0
                        lastRipplePulseTime = now
                        drawRippleDragAccum = 0
                        if let r0 = Self.rippleRingSpec(ringIndex: 0, originHz: yHz, baseStrength: dyn) {
                            let lvl = applyPerceptualCurve(rawStrength: r0.strength, transientEnergy: 0.85, presetCap: 0.82, userIntensity: curIntensity, envelopeGain: 1.0)
                            if lvl >= 0.03 {
                                immediateRippleTap = (r0.hz, r0.subHz, r0.durationMs, lvl, min(1.0, lvl / 0.82))
                            }
                        }
                    }
                }

                slot.active = true
                slot.identifier = ident
                slot.x = nx; slot.y = ny
                slot.size = normPressure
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

        let hasPendingEvent = (pendingElasticSnap > 0.14) || (rippleEnergy > 0.04) || (rippleNextRingIndex < 5) || !immediatePadHits.isEmpty
        if anyMoving || anyActive || hasPendingEvent {
            drawLastActivityTime = now
        }
        let needWake = !drawTimerRunning && (anyMoving || anyActive || hasPendingEvent)
        if let pad = immediatePadHits.last {
            _lastOutputLevel = pad.level
            _lastFrequencyHz = Self.drumPadVoiceChain(forPadIndex: pad.padIdx).first?.tones[0].hz ?? 80.0
        } else if let rip = immediateRippleTap {
            _lastOutputLevel = rip.level
            _lastFrequencyHz = rip.hz
        } else if let clk = immediateMicroClick {
            _lastOutputLevel = clk.level
            _lastFrequencyHz = clk.hz
        }
        os_unfair_lock_unlock(&lock)

        // Fire < 1 ms immediate event-driven Draw 2.0 pulses outside lock + #105 Vibe Link key flash!
        if !immediatePadHits.isEmpty, (curMock || curPtr != nil) {
            var peakLight: Float = 0
            for pad in immediatePadHits {
                let chain = Self.drumPadVoiceChain(forPadIndex: pad.padIdx)
                peakLight = max(peakLight, pad.lightIntensity)
                if let stage0 = chain.first,
                   let clean0 = Self.sanitizeActuation(tones: stage0.tones, durationMs: stage0.durationMs, level: pad.level * stage0.levelScale, allowVocalFormants: false) {
                    fireSanitized(clean0, ptr: curPtr, allowVocalFormants: false, isSustain: false, now: now)
                }
                // Isolated secondary voice decay stage (e.g. 808 Kick sub boom / Snare wire tail) guarded by per-pad token!
                for stage in chain.dropFirst() {
                    let delayMs = stage.delayMs
                    let stageTones = stage.tones
                    let stageMs = stage.durationMs
                    let stageLvl = pad.level * stage.levelScale
                    let padIdx = pad.padIdx
                    let vGen = pad.voiceGen
                    macHapticQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                        guard let self else { return }
                        os_unfair_lock_lock(&self.lock)
                        let stillValid = self.drawModeActive && self.drawSessionGen == curSessionGen && self.padVoiceGens[padIdx] == vGen
                        os_unfair_lock_unlock(&self.lock)
                        guard stillValid else { return }
                        self.actuateIfOpen(tones: stageTones, durationMs: stageMs, level: stageLvl)
                    }
                }
            }
            vibeLink?.triggerInteractiveLightPulse(intensity: peakLight, decayMs: 130)
        } else if let rip = immediateRippleTap, (curMock || curPtr != nil),
                  let clean = Self.sanitizeActuation(tones: [(hz: rip.hz, amp: 0.78), (hz: rip.subHz, amp: 0.22)], durationMs: rip.ms, level: rip.level, allowVocalFormants: false) {
            fireSanitized(clean, ptr: curPtr, allowVocalFormants: false, isSustain: false, now: now)
            vibeLink?.triggerInteractiveLightPulse(intensity: rip.lightIntensity * 0.85, decayMs: 150)
        } else if let clk = immediateMicroClick, (curMock || curPtr != nil),
                  let clean = Self.sanitizeActuation(tones: [(hz: clk.hz, amp: 0.80), (hz: max(84.0, clk.hz * 0.52), amp: 0.20)], durationMs: 8.5, level: clk.level, allowVocalFormants: false) {
            fireSanitized(clean, ptr: curPtr, allowVocalFormants: false, isSustain: false, now: now)
        }

        if needWake { wakeDrawTimer() }
    }

    // MARK: - drawQueue-Owned Timer & 60 Hz Continuous Texture Tick (VE-3 + #104 250 ms Idle Sleep)

    func wakeDrawTimer() {
        drawQueue.async { [weak self] in
            guard let self else { return }
            os_unfair_lock_lock(&self.lock)
            let active = self.drawModeActive
            let gen = self.drawSessionGen
            let alreadyRunning = self.drawTimerRunning
            if active && !alreadyRunning { self.drawTimerRunning = true }
            os_unfair_lock_unlock(&self.lock)

            guard active, !alreadyRunning else { return }

            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: self.drawQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in
                self?.processDrawTick(expectedGen: gen)
            }
            self.drawTimer = timer
            timer.resume()
        }
    }

    func stopDrawTimer() {
        drawQueue.sync { [weak self] in
            guard let self else { return }
            self.drawTimer?.cancel()
            self.drawTimer = nil
            os_unfair_lock_lock(&self.lock)
            self.drawTimerRunning = false
            os_unfair_lock_unlock(&self.lock)
        }
    }

    private func processDrawTick(expectedGen: UInt64) {
        let now = CACurrentMediaTime()
        let dt: Float = 0.016

        os_unfair_lock_lock(&lock)
        // VE-3: strictly enforce monotonic drawSessionGen
        guard drawModeActive, drawSessionGen == expectedGen else {
            drawTimerRunning = false
            os_unfair_lock_unlock(&lock)
            drawTimer?.cancel()
            drawTimer = nil
            return
        }

        let ptr = motorPointer
        let mock = mockHardwareMode
        let intensity = drawIntensity
        let texture = drawTexture
        let wantSpectrum = drawSpectrumEnabled
        let usingMT = (now - lastMTFrameTime) < 0.35

        let elasticSnap = pendingElasticSnap
        pendingElasticSnap = 0
        if activePadIndex >= 0 && now > activePadDecayUntil { activePadIndex = -1 }
        let curPadIdx = activePadIndex

        var activeCount = 0
        var totalSpeed: Float = 0
        var maxSpeed: Float = 0
        var totalPressure: Float = 0
        var avgX: Float = 0.5
        var avgY: Float = 0.5
        var maxCurrentStretch: Float = 0

        if wantSpectrum {
            for b in 0..<drawVisualBars.count { drawVisualBars[b] *= 0.66 }
        }

        if usingMT {
            var sumX: Float = 0, sumY: Float = 0
            for i in 0..<fingerSlots.count {
                let s = fingerSlots[i]
                guard s.active && (now - s.lastSeen) < 0.09 else { continue }
                activeCount += 1
                totalSpeed += s.speed
                if s.speed > maxSpeed { maxSpeed = s.speed }
                totalPressure += s.size
                sumX += s.x; sumY += s.y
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
            if activeCount > 0 {
                avgX = sumX / Float(activeCount)
                avgY = sumY / Float(activeCount)
            }
        } else if (now - lastPointerDrawTime) < 0.08 && pointerDrawSpeed > 0.02 {
            activeCount = 1
            totalSpeed = pointerDrawSpeed; maxSpeed = pointerDrawSpeed; totalPressure = 0.5
            avgX = pointerDrawNormX; avgY = pointerDrawNormY
        } else {
            pointerDrawSpeed *= 0.45
        }

        // VE-3 & #118 Generation-guarded Elastic release recoil snap (zero usleep!)
        if texture == .elastic && elasticSnap > 0.14 && intensity > 0.005 {
            let snapRaw = min(1.0, 0.46 + elasticSnap * 0.54)
            let snapLvl = applyPerceptualCurve(rawStrength: snapRaw, transientEnergy: 1.0, presetCap: 0.86, userIntensity: intensity, envelopeGain: 1.0)
            _lastOutputLevel = snapLvl
            _lastFrequencyHz = 74.0
            let barsCopy = wantSpectrum ? drawVisualBars : TactileFrame.emptySpectrum
            os_unfair_lock_unlock(&lock)

            if snapLvl >= 0.03 {
                macHapticQueue.async { [weak self] in
                    guard let self else { return }
                    os_unfair_lock_lock(&self.lock)
                    let ok1 = self.drawModeActive && self.drawSessionGen == expectedGen
                    os_unfair_lock_unlock(&self.lock)
                    guard ok1 else { return }
                    self.actuateIfOpen(tones: [(hz: 172.0, amp: 0.78), (hz: 96.0, amp: 0.22)], durationMs: 8.5, level: snapLvl * 0.88)
                    self.macHapticQueue.asyncAfter(deadline: .now() + .milliseconds(24)) { [weak self] in
                        guard let self else { return }
                        os_unfair_lock_lock(&self.lock)
                        let ok2 = self.drawModeActive && self.drawSessionGen == expectedGen
                        os_unfair_lock_unlock(&self.lock)
                        guard ok2 else { return }
                        self.actuateIfOpen(tones: [(hz: 72.0, amp: 0.76), (hz: 112.0, amp: 0.24)], durationMs: 18.0, level: snapLvl)
                    }
                }
            }
            onDrawTelemetry?(DrawTelemetry(activeFingers: activeCount, outputLevel: min(1.0, snapLvl / 0.86), frequencyHz: 74.0, activePadIndex: -1, rippleEnergy: 0, ripplePhase: 0, spectrum: barsCopy))
            return
        }

        // Smooth concentric, critically damped Ripple waves (5 expanding rings then dead silent; drag wakes distance-paced)
        if texture == .ripple && intensity > 0.005 {
            if activeCount > 0 && maxSpeed > 0.08 {
                // Distance-paced smooth water wake while dragging across the glass
                drawRippleDragAccum += Double(maxSpeed * dt)
                if drawRippleDragAccum >= 0.11 {
                    drawRippleDragAccum.formTruncatingRemainder(dividingBy: 0.11)
                    let dragHz = 78.0 + Double(avgY) * 112.0
                    let dragStr = min(0.76, 0.28 + powf(min(1.0, maxSpeed / 1.8), 0.75) * 0.48)
                    rippleOriginTime = now
                    rippleOriginHz = dragHz
                    rippleBaseStrength = dragStr
                    rippleNextRingIndex = 0
                    rippleEnergy = max(rippleEnergy, dragStr)
                    ripplePhase = 0
                }
            }
            if rippleNextRingIndex < 5 || rippleEnergy > 0.04 {
                let elapsedMs = Int(((now - rippleOriginTime) * 1000.0).rounded())
                rippleEnergy *= expf(-dt / 0.19)
                ripplePhase = min(1.0, Float(max(0, elapsedMs)) / 360.0)
                var ringFire: (hz: Double, subHz: Double, ms: Double, lvl: Float)? = nil
                if let spec = Self.rippleRingSpec(ringIndex: rippleNextRingIndex, originHz: rippleOriginHz, baseStrength: rippleBaseStrength) {
                    if elapsedMs >= spec.delayMs {
                        rippleNextRingIndex += 1
                        lastRipplePulseTime = now
                        let lvl = applyPerceptualCurve(rawStrength: spec.strength, transientEnergy: 0.65, presetCap: 0.80, userIntensity: intensity, envelopeGain: 1.0)
                        if lvl >= 0.03 {
                            ringFire = (spec.hz, spec.subHz, spec.durationMs, lvl)
                            _lastOutputLevel = lvl
                            _lastFrequencyHz = spec.hz
                        }
                    }
                } else {
                    rippleNextRingIndex = 99
                }
                if rippleNextRingIndex >= 5 && rippleEnergy <= 0.04 {
                    rippleEnergy = 0
                    _lastOutputLevel = 0
                    _lastFrequencyHz = 0
                }
                let rE = rippleEnergy, rP = ripplePhase
                let barsCopy = wantSpectrum ? drawVisualBars : TactileFrame.emptySpectrum
                os_unfair_lock_unlock(&lock)

                if let rf = ringFire, (mock || ptr != nil),
                   let clean = Self.sanitizeActuation(tones: [(hz: rf.hz, amp: 0.78), (hz: rf.subHz, amp: 0.22)], durationMs: rf.ms, level: rf.lvl, allowVocalFormants: false) {
                    fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: false, now: now)
                }
                onDrawTelemetry?(DrawTelemetry(activeFingers: activeCount, outputLevel: min(1.0, (ringFire?.lvl ?? 0) / 0.80), frequencyHz: ringFire?.hz ?? 0, activePadIndex: -1, rippleEnergy: rE, ripplePhase: rP, spectrum: barsCopy))
                return
            }
        }

        // #104 0% CPU auto-sleep 250 ms after finger lift
        if activeCount == 0 && rippleEnergy <= 0.04 && rippleNextRingIndex >= 5 && (now - drawLastActivityTime) > 0.25 {
            drawSmoothSpeed = 0
            drawClickDistanceAccum = 0
            drawElasticAccum = 0
            drawRippleDragAccum = 0
            rippleEnergy = 0
            rippleNextRingIndex = 99
            activePadIndex = -1
            _lastOutputLevel = 0
            _lastFrequencyHz = 0
            for b in 0..<drawVisualBars.count { drawVisualBars[b] = 0 }
            drawTimerRunning = false
            os_unfair_lock_unlock(&lock)

            drawTimer?.cancel()
            drawTimer = nil
            onDrawTelemetry?(DrawTelemetry(activeFingers: 0, outputLevel: 0, frequencyHz: 0, activePadIndex: -1, rippleEnergy: 0, ripplePhase: 0, spectrum: TactileFrame.emptySpectrum))
            return
        }

        // Drum Pads & Micro-Clicks fire directly on < 1 ms MT events; keep UI telemetry alive while active
        if texture == .drumPads || texture == .microClicks || activeCount == 0 || maxSpeed < 0.018 || intensity <= 0.005 {
            if activeCount == 0 || maxSpeed < 0.018 { drawSmoothSpeed *= 0.35 }
            let outLvl = _lastOutputLevel
            let outHz = _lastFrequencyHz
            let barsCopy = wantSpectrum ? drawVisualBars : TactileFrame.emptySpectrum
            os_unfair_lock_unlock(&lock)
            onDrawTelemetry?(DrawTelemetry(activeFingers: activeCount, outputLevel: min(1.0, outLvl / 0.86), frequencyHz: outHz, activePadIndex: curPadIdx, rippleEnergy: rippleEnergy, ripplePhase: ripplePhase, spectrum: barsCopy))
            return
        }

        // Continuous 2D (X + Y) Regular, Elastic & Ripple-drag textures
        let blendedSpeed = (maxSpeed * 0.68 + (totalSpeed / Float(activeCount)) * 0.32)
        drawSmoothSpeed += (blendedSpeed - drawSmoothSpeed) * 0.42
        let stepDist = Double(drawSmoothSpeed * dt)
        drawStrokeDistance += stepDist

        let pressureWarmth = min(1.0, totalPressure / Float(max(1, activeCount)))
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
            // 2D (X + Y): Y controls bass weight vs fine grain (62–210 Hz); X adds harmonic tilt
            let slowFactor = max(0.0, 1.0 - Double(drawSmoothSpeed / 0.55))
            let spatialGrain = 0.52 + 0.48 * sin(drawStrokeDistance * 165.0)
            let grainEnv = Float(1.0 - slowFactor * (1.0 - spatialGrain) * 0.65)
            let yBase = 64.0 + Double(avgY) * 126.0
            let xTilt = Double(avgX - 0.5) * 18.0
            primaryHz = min(Self.maxTactileHz, max(Self.minTactileHz, yBase + xTilt + Double(speedNorm) * 20.0 - Double(pressureWarmth) * 16.0))
            tones = layeredDrawTones(primaryHz: primaryHz, activeCount: activeCount)
            rawStroke = min(1.0, (0.24 + speedNorm * 0.66 + pressureWarmth * 0.14) * grainEnv * fingerFullness)
            transientEnergy = Float(slowFactor) * 0.55 + speedNorm * 0.35
            durationMs = slowFactor > 0.45 ? 13.5 : 18.0

        case .elastic:
            let params = Self.elasticParameters(forStretch: maxCurrentStretch)
            drawElasticAccum += stepDist
            if drawElasticAccum >= params.interval {
                drawElasticAccum.formTruncatingRemainder(dividingBy: params.interval)
                primaryHz = params.hz
                tones = [(hz: primaryHz, amp: 0.74), (hz: max(62.0, primaryHz * 0.54), amp: 0.26)]
                rawStroke = min(1.0, params.rawStrength * fingerFullness)
                transientEnergy = 0.85
                durationMs = 10.0
            } else {
                shouldFire = false
            }

        case .ripple:
            shouldFire = false

        case .microClicks, .drumPads:
            shouldFire = false
        }

        let finalLevel = shouldFire
            ? applyPerceptualCurve(rawStrength: rawStroke, transientEnergy: transientEnergy, presetCap: 0.84, userIntensity: intensity, envelopeGain: 1.0)
            : 0.0

        _lastOutputLevel = finalLevel
        _lastFrequencyHz = finalLevel >= 0.03 ? primaryHz : 0
        let barsCopy = wantSpectrum ? drawVisualBars : TactileFrame.emptySpectrum
        let rE = rippleEnergy, rP = ripplePhase
        os_unfair_lock_unlock(&lock)

        if (mock || ptr != nil), shouldFire, finalLevel >= 0.03,
           let clean = Self.sanitizeActuation(tones: tones, durationMs: durationMs, level: finalLevel, allowVocalFormants: false) {
            fireSanitized(clean, ptr: ptr, allowVocalFormants: false, isSustain: texture == .regular, now: now)
        }

        onDrawTelemetry?(DrawTelemetry(
            activeFingers: activeCount,
            outputLevel: min(1.0, finalLevel / 0.84),
            frequencyHz: finalLevel >= 0.03 ? primaryHz : 0,
            activePadIndex: curPadIdx,
            rippleEnergy: rE,
            ripplePhase: rP,
            spectrum: barsCopy
        ))
    }

    private func layeredDrawTones(primaryHz: Double, activeCount: Int) -> [(hz: Double, amp: Double)] {
        if activeCount >= 3 {
            return [(max(62.0, primaryHz * 0.68), 0.44), (primaryHz, 0.36), (min(210.0, primaryHz * 1.38), 0.20)]
        } else if activeCount == 2 {
            return [(max(64.0, primaryHz * 0.78), 0.54), (min(208.0, primaryHz * 1.24), 0.46)]
        } else {
            return [(primaryHz, 0.82), (min(210.0, primaryHz * 1.22), 0.18)]
        }
    }
}
