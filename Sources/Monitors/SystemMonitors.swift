// SystemMonitors.swift
// VibePAD V5 — Zero-Polling Mac Haptics Monitor (18 Kinds, 8 Filter Categories #91)
// & Palm-Cool Thermal Guard (#44)
//
// Preserves 100% of V4 zero-permission events (Volume, Brightness, Mute, Space Swipe, App Switch)
// and adds 11 V5 zero-polling events:
//   - Power/Charger Plug & Unplug (PWR) + Low-Battery 20% & 10% Heartbeat (BATT, #87) via IOKit.ps
//   - Gapless-Aware Track Skip (TRACK, #40) + Play/Pause (PLAY, #24) via DistributedNotificationCenter
//   - AirPods / Headphones Connected Tap (AUDIO, #23) via OutputRouteMonitor hook
//   - External Monitor Dock Pulse (DISP, #26) via didChangeScreenParametersNotification
//   - Removable USB/SD/DMG Mount & Eject (DRIVE, #41) via NSWorkspace mount/unmount (removable-only)
//   - Dark/Light Mode Flip (THEME, #42) via AppleInterfaceThemeChangedNotification
//   - Lid-Open Gentle Wake Pulse (WAKE, #61) after > 5 min sleep
//   - Lazy Screen-Edge Rubber Bumper (EDGE, #117) via .mouseMoved strictly when enabled & no game/fullscreen active
//   - (SCROLL #115 runs directly inside VibeEngine's 125 Hz Multitouch feed.)

import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
import Foundation
import IOKit.ps
import QuartzCore

// MARK: - C-Callback Bridges (DisplayServices + IOKit Power Source)

private final class BrightnessCallbackRegistry: @unchecked Sendable {
    static let shared = BrightnessCallbackRegistry()
    private var lock = os_unfair_lock()
    private weak var monitor: MacHapticsMonitor?

    func register(_ monitor: MacHapticsMonitor) {
        os_unfair_lock_lock(&lock)
        self.monitor = monitor
        os_unfair_lock_unlock(&lock)
    }

    func unregister(_ monitor: MacHapticsMonitor) {
        os_unfair_lock_lock(&lock)
        if self.monitor === monitor { self.monitor = nil }
        os_unfair_lock_unlock(&lock)
    }

    func notifyChange() {
        os_unfair_lock_lock(&lock)
        let target = monitor
        os_unfair_lock_unlock(&lock)
        target?.handleBrightnessNotificationFromC()
    }
}

private final class PowerCallbackRegistry: @unchecked Sendable {
    static let shared = PowerCallbackRegistry()
    private var lock = os_unfair_lock()
    private weak var monitor: MacHapticsMonitor?

    func register(_ monitor: MacHapticsMonitor) {
        os_unfair_lock_lock(&lock)
        self.monitor = monitor
        os_unfair_lock_unlock(&lock)
    }

    func unregister(_ monitor: MacHapticsMonitor) {
        os_unfair_lock_lock(&lock)
        if self.monitor === monitor { self.monitor = nil }
        os_unfair_lock_unlock(&lock)
    }

    func notifyPowerChanged() {
        os_unfair_lock_lock(&lock)
        let target = monitor
        os_unfair_lock_unlock(&lock)
        target?.handlePowerSourceChangedFromC()
    }
}

// MARK: - MacHapticsMonitor (Zero Polling, Zero Extra Permissions)

final class MacHapticsMonitor: @unchecked Sendable {
    var onMacHaptic: (@Sendable (MacHapticKind) -> Void)?
    /// Fires on every track boundary (even when gapless suppresses the haptic) so VibeLink/BeatGrid reset (#101).
    var onTrackTransition: (@Sendable (_ isNaturalGapless: Bool) -> Void)?

    private typealias DSGetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSCallback      = @convention(c) (UnsafeMutableRawPointer?, CFDictionary?) -> Void
    private typealias DSRegister      = @convention(c) (CGDirectDisplayID, UnsafeMutableRawPointer?, DSCallback) -> Int32
    private typealias DSUnregister    = @convention(c) (CGDirectDisplayID, UnsafeMutableRawPointer?) -> Int32

    private static let brightnessCallback: DSCallback = { _, _ in
        BrightnessCallbackRegistry.shared.notifyChange()
    }

    private static let powerSourceCallback: IOPowerSourceCallbackType = { _ in
        PowerCallbackRegistry.shared.notifyPowerChanged()
    }

    private let queue = DispatchQueue(label: "com.vibepad.machaptics", qos: .userInteractive)
    private var stateLock = os_unfair_lock()

    private var isMonitoring: Bool = false
    private var startedAt: CFTimeInterval = 0

    // #91 Per-Event Category Filter (all 8 enabled by default)
    private var enabledCategories: Set<MacHapticCategory> = Set(MacHapticCategory.allCases)
    private var edgeBumperSuppressed: Bool = false

    // CoreAudio Volume & Mute state
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var watchedOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var volumeListener: AudioObjectPropertyListenerBlock?
    private var volumeFallbackListener: AudioObjectPropertyListenerBlock?
    private var muteListener: AudioObjectPropertyListenerBlock?
    private var lastVolume: Float = -1
    private var lastMuted: Bool?
    private var lastVolumeFire: CFTimeInterval = 0

    // DisplayServices Brightness state
    private var dsHandle: UnsafeMutableRawPointer?
    private var dsGetBrightness: DSGetBrightness?
    private var dsRegister: DSRegister?
    private var dsUnregister: DSUnregister?
    private var watchedDisplayID: CGDirectDisplayID = 0
    private var brightnessRegistered: Bool = false
    private var lastBrightness: Float = -1
    private var lastBrightnessFire: CFTimeInterval = 0

    // Main-thread Workspace / Notification observers
    private var spaceObserver: NSObjectProtocol?
    private var appObserver: NSObjectProtocol?
    private var mountObserver: NSObjectProtocol?
    private var unmountObserver: NSObjectProtocol?
    private var screenParamObserver: NSObjectProtocol?
    private var musicDistObserver: NSObjectProtocol?
    private var spotifyDistObserver: NSObjectProtocol?
    private var themeDistObserver: NSObjectProtocol?
    private var mouseMoveMonitor: Any?

    // IOKit Power Source RunLoop source (main run loop, zero polling)
    private var powerRunLoopSource: CFRunLoopSource?
    private var lastACPowerState: Bool?
    private var firedLowBattery20: Bool = false
    private var firedLowBattery10: Bool = false

    // Cooldowns & State Trackers
    private var lastSpaceFire: CFTimeInterval = 0
    private var lastAppFire: CFTimeInterval = 0
    private var lastDisplayFire: CFTimeInterval = 0
    private var lastThemeFire: CFTimeInterval = 0
    private var lastDisplaySignature: String = ""
    private var lastAudioRouteFire: CFTimeInterval = 0
    private var lastSleepTimestamp: CFTimeInterval = 0

    // #40 Gapless-Aware Track Change & #24 Play/Pause State
    private var lastTrackKey: String?
    private var lastTrackStartedAt: CFTimeInterval = 0
    private var lastTrackDurationSec: Double = 0
    private var lastPlayerPlaying: Bool?
    private var lastPlayPauseFire: CFTimeInterval = 0
    private var lastTrackFire: CFTimeInterval = 0

    // #117 Screen-Edge Rubber Bumper State
    private var lastMousePoint: CGPoint?
    private var lastMouseTime: CFTimeInterval = 0
    private var edgeLatched: Bool = false
    private var lastEdgeBumpTime: CFTimeInterval = 0

    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    init(enabledCategories: Set<MacHapticCategory> = Set(MacHapticCategory.allCases)) {
        self.enabledCategories = enabledCategories
        if let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW) {
            self.dsHandle = h
            if let p = dlsym(h, "DisplayServicesGetBrightness") {
                self.dsGetBrightness = unsafeBitCast(p, to: DSGetBrightness.self)
            }
            if let p = dlsym(h, "DisplayServicesRegisterForBrightnessChangeNotifications") {
                self.dsRegister = unsafeBitCast(p, to: DSRegister.self)
            }
            if let p = dlsym(h, "DisplayServicesUnregisterForBrightnessChangeNotifications") {
                self.dsUnregister = unsafeBitCast(p, to: DSUnregister.self)
            }
        }
    }

    deinit {
        stop()
    }

    // MARK: - Category Filter & Game/Fullscreen Suppression (#91, #117)

    func setEnabledCategories(_ categories: Set<MacHapticCategory>) {
        os_unfair_lock_lock(&stateLock)
        enabledCategories = categories
        os_unfair_lock_unlock(&stateLock)
        DispatchQueue.main.async { [weak self] in
            self?.reconcileMouseEdgeMonitorOnMain()
        }
    }

    func isCategoryEnabled(_ category: MacHapticCategory) -> Bool {
        os_unfair_lock_lock(&stateLock)
        let allowed = enabledCategories.contains(category)
        os_unfair_lock_unlock(&stateLock)
        return allowed
    }

    func setEdgeBumperSuppressed(_ suppressed: Bool) {
        os_unfair_lock_lock(&stateLock)
        edgeBumperSuppressed = suppressed
        os_unfair_lock_unlock(&stateLock)
        DispatchQueue.main.async { [weak self] in
            self?.reconcileMouseEdgeMonitorOnMain()
        }
    }

    /// True if the lazy `.mouseMoved` monitor is currently installed (verified in unit tests).
    var isMouseEdgeMonitorActiveForTesting: Bool {
        mouseMoveMonitor != nil
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in
            self?.startHardwareListeners()
        }
        DispatchQueue.main.async { [weak self] in
            self?.startMainObservers()
        }
    }

    func stop() {
        queue.sync { [weak self] in
            self?.stopHardwareListeners()
        }
        if Thread.isMainThread {
            stopMainObservers()
        } else {
            DispatchQueue.main.sync { [weak self] in
                self?.stopMainObservers()
            }
        }
    }

    // MARK: - External Hook: Audio Route Connected (#23) & Sleep/Wake (#61)

    /// Called by `OutputRouteMonitor` when headphones/AirPods transition from disconnected -> connected.
    func notifyAudioRouteConnected() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&stateLock)
        let monitoring = isMonitoring
        let warmupDone = (now - startedAt) >= 1.5
        let tooSoon = (now - lastAudioRouteFire) < 0.8
        if monitoring && warmupDone && !tooSoon {
            lastAudioRouteFire = now
        }
        os_unfair_lock_unlock(&stateLock)
        guard monitoring && warmupDone && !tooSoon else { return }
        emit(.audioRouteConnected)
    }

    /// Records the moment the Mac goes to sleep so `handleSystemWake` can trigger #61 after > 5 min.
    func recordSystemSleep(at now: CFTimeInterval = CACurrentMediaTime()) {
        os_unfair_lock_lock(&stateLock)
        lastSleepTimestamp = now
        os_unfair_lock_unlock(&stateLock)
    }

    /// #61 Lid-Open Gentle Wake Pulse: fires once if Mac slept > 300 s and monitor is active.
    @discardableResult
    func handleSystemWake(at now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        os_unfair_lock_lock(&stateLock)
        let monitoring = isMonitoring
        let sleptAt = lastSleepTimestamp
        lastSleepTimestamp = 0
        os_unfair_lock_unlock(&stateLock)
        guard monitoring, sleptAt > 0, (now - sleptAt) > 300.0 else { return false }
        emit(.wakeGreeting)
        return true
    }

    // MARK: - Main-Thread Zero-Polling Observers

    private func startMainObservers() {
        guard spaceObserver == nil else {
            reconcileMouseEdgeMonitorOnMain()
            return
        }

        // 1. Space Swipe
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            guard (now - self.lastSpaceFire) >= 0.16 else { return }
            self.lastSpaceFire = now
            self.emit(.spaceSwipe)
        }

        // 2. App Switch
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier == self.ownPID {
                return
            }
            let now = CACurrentMediaTime()
            guard (now - self.lastAppFire) >= 0.16 else { return }
            self.lastAppFire = now
            self.emit(.appSwitch)
        }

        // 3. Removable USB / SD / DMG Mount & Eject (#41)
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            guard Self.isRemovableVolumeURL(url) else { return }
            self.emit(.volumeMounted(mounted: true))
        }

        unmountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            guard Self.isRemovableVolumePathOnly(url.path) else { return }
            self.emit(.volumeMounted(mounted: false))
        }

        // 4. External Monitor Dock (#26)
        lastDisplaySignature = Self.currentDisplayTopologySignature()
        screenParamObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let sig = Self.currentDisplayTopologySignature()
            let now = CACurrentMediaTime()
            guard sig != self.lastDisplaySignature else { return }
            self.lastDisplaySignature = sig
            guard (now - self.lastDisplayFire) >= 0.40 else { return }
            self.lastDisplayFire = now
            self.emit(.displayTopologyChanged)
        }

        // 5. Gapless-Aware Track Change (#40) + Play/Pause (#24)
        let dnc = DistributedNotificationCenter.default()
        musicDistObserver = dnc.addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleDistributedMediaNotification(note)
        }
        spotifyDistObserver = dnc.addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleDistributedMediaNotification(note)
        }

        // 6. Dark / Light Mode Flip (#42)
        themeDistObserver = dnc.addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            guard (now - self.lastThemeFire) >= 0.35 else { return }
            self.lastThemeFire = now
            self.emit(.themeAppearanceFlipped)
        }

        // 7. IOKit Power Source (Charger Plug/Unplug PWR + Low-Battery 20%/10% #87)
        PowerCallbackRegistry.shared.register(self)
        if let initial = Self.readSystemPowerSnapshot() {
            lastACPowerState = initial.isACPower
            if let pct = initial.batteryPercent {
                if pct <= 20 { firedLowBattery20 = true }
                if pct <= 10 { firedLowBattery10 = true }
            }
        }
        if let src = IOPSNotificationCreateRunLoopSource(Self.powerSourceCallback, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            powerRunLoopSource = src
        }

        // 8. Lazy Screen-Edge Rubber Bumper (#117)
        reconcileMouseEdgeMonitorOnMain()
    }

    private func stopMainObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        if let obs = spaceObserver { ws.removeObserver(obs); spaceObserver = nil }
        if let obs = appObserver { ws.removeObserver(obs); appObserver = nil }
        if let obs = mountObserver { ws.removeObserver(obs); mountObserver = nil }
        if let obs = unmountObserver { ws.removeObserver(obs); unmountObserver = nil }
        if let obs = screenParamObserver { NotificationCenter.default.removeObserver(obs); screenParamObserver = nil }

        let dnc = DistributedNotificationCenter.default()
        if let obs = musicDistObserver { dnc.removeObserver(obs); musicDistObserver = nil }
        if let obs = spotifyDistObserver { dnc.removeObserver(obs); spotifyDistObserver = nil }
        if let obs = themeDistObserver { dnc.removeObserver(obs); themeDistObserver = nil }

        if let src = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            powerRunLoopSource = nil
        }
        PowerCallbackRegistry.shared.unregister(self)

        if let m = mouseMoveMonitor {
            NSEvent.removeMonitor(m)
            mouseMoveMonitor = nil
        }
        lastMousePoint = nil
        edgeLatched = false
    }

    /// Lazily installs or removes the `.mouseMoved` global monitor so it consumes **0** callbacks
    /// whenever disabled in `Events` or while a game / full-screen arena is active (#117).
    private func reconcileMouseEdgeMonitorOnMain() {
        os_unfair_lock_lock(&stateLock)
        let shouldInstall = isMonitoring && enabledCategories.contains(.screenEdge) && !edgeBumperSuppressed
        os_unfair_lock_unlock(&stateLock)

        if shouldInstall && mouseMoveMonitor == nil {
            mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                self?.handleGlobalMouseMovedOnMain()
            }
        } else if !shouldInstall, let m = mouseMoveMonitor {
            NSEvent.removeMonitor(m)
            mouseMoveMonitor = nil
            lastMousePoint = nil
            edgeLatched = false
        }
    }

    private func handleGlobalMouseMovedOnMain() {
        let loc = NSEvent.mouseLocation
        let screenRects = NSScreen.screens.map(\.frame)
        let now = CACurrentMediaTime()
        if let velocity = evaluateScreenEdge(point: loc, screens: screenRects, now: now) {
            emit(.screenEdgeBump(velocity: velocity))
        }
    }

    // MARK: - Pure Testable Evaluators (#40, #41, #87, #117)

    /// Pure `#117` Screen-Edge Rubber Bumper evaluator:
    /// Checks outer `NSScreen` bounds, skips internal seams shared between adjacent monitors,
    /// requires `>= 12 pt` retreat hysteresis + `180 ms` cooldown, and returns velocity `0...1` on impact.
    func evaluateScreenEdge(point: CGPoint, screens: [CGRect], now: CFTimeInterval) -> Float? {
        guard !screens.isEmpty else { return nil }
        // Find the screen currently containing (or nearest to) the cursor
        let currentScreen = screens.first(where: { $0.insetBy(dx: -2, dy: -2).contains(point) }) ?? screens[0]

        let edgeMargin: CGFloat = 1.5
        let releaseMargin: CGFloat = 12.0

        let nearLeft   = (point.x - currentScreen.minX) <= edgeMargin
        let nearRight  = (currentScreen.maxX - point.x) <= edgeMargin
        let nearBottom = (point.y - currentScreen.minY) <= edgeMargin
        let nearTop    = (currentScreen.maxY - point.y) <= edgeMargin

        // Skip shared seams where another display borders this edge
        let hasAdjacentLeft = screens.contains { other in
            other != currentScreen && abs(other.maxX - currentScreen.minX) <= 4 &&
            point.y >= other.minY - 2 && point.y <= other.maxY + 2
        }
        let hasAdjacentRight = screens.contains { other in
            other != currentScreen && abs(other.minX - currentScreen.maxX) <= 4 &&
            point.y >= other.minY - 2 && point.y <= other.maxY + 2
        }
        let hasAdjacentBottom = screens.contains { other in
            other != currentScreen && abs(other.maxY - currentScreen.minY) <= 4 &&
            point.x >= other.minX - 2 && point.x <= other.maxX + 2
        }
        let hasAdjacentTop = screens.contains { other in
            other != currentScreen && abs(other.minY - currentScreen.maxY) <= 4 &&
            point.x >= other.minX - 2 && point.x <= other.maxX + 2
        }

        let hittingOuterEdge =
            (nearLeft && !hasAdjacentLeft) ||
            (nearRight && !hasAdjacentRight) ||
            (nearBottom && !hasAdjacentBottom) ||
            (nearTop && !hasAdjacentTop)

        let retreatedFromEdges =
            (point.x - currentScreen.minX) >= releaseMargin &&
            (currentScreen.maxX - point.x) >= releaseMargin &&
            (point.y - currentScreen.minY) >= releaseMargin &&
            (currentScreen.maxY - point.y) >= releaseMargin

        var speedNorm: Float = 0.45
        if let prev = lastMousePoint {
            let dt = max(0.004, min(0.25, now - lastMouseTime))
            let dist = hypot(Double(point.x - prev.x), Double(point.y - prev.y))
            let pxPerSec = dist / dt
            speedNorm = vibeSanitizeFloat(Float((pxPerSec - 220.0) / 2200.0), min: 0.18, max: 1.0, fallback: 0.42)
        }
        lastMousePoint = point
        lastMouseTime = now

        if retreatedFromEdges {
            edgeLatched = false
            return nil
        }

        guard hittingOuterEdge, !edgeLatched, (now - lastEdgeBumpTime) >= 0.180 else {
            return nil
        }
        edgeLatched = true
        lastEdgeBumpTime = now
        return speedNorm
    }

    /// Pure `#40` Gapless-Aware Track Change & `#24` Play/Pause state machine.
    /// Returns any emitted `MacHapticKind`s (empty when natural gapless album flow suppresses `TRACK`).
    @discardableResult
    func processMediaPlayerEvent(
        trackKey: String?,
        isPlaying: Bool?,
        totalDurationSec: Double?,
        now: CFTimeInterval
    ) -> [MacHapticKind] {
        var emitted: [MacHapticKind] = []

        if let playing = isPlaying {
            if let prevPlaying = lastPlayerPlaying, prevPlaying != playing {
                if (now - lastPlayPauseFire) >= 0.14 {
                    lastPlayPauseFire = now
                    emitted.append(.playPauseToggled(playing: playing))
                }
            }
            lastPlayerPlaying = playing
        }

        if let key = trackKey, !key.isEmpty {
            if let prevKey = lastTrackKey, prevKey != key {
                let elapsed = now - lastTrackStartedAt
                let prevDur = lastTrackDurationSec
                // #40 Gapless Filter: natural end of track within ±2.5 s of duration -> silent haptic, still reset BeatGrid!
                let isNaturalGapless = (prevDur > 8.0) && (abs(elapsed - prevDur) <= 2.5)
                onTrackTransition?(isNaturalGapless)

                if !isNaturalGapless && (now - lastTrackFire) >= 0.25 {
                    lastTrackFire = now
                    emitted.append(.trackChanged)
                }
            }
            if key != lastTrackKey {
                lastTrackKey = key
                lastTrackStartedAt = now
                lastTrackDurationSec = (totalDurationSec ?? 0) > 0 ? (totalDurationSec ?? 0) : 0
            } else if let dur = totalDurationSec, dur > 0 {
                lastTrackDurationSec = dur
            }
        }

        for kind in emitted {
            emit(kind)
        }
        return emitted
    }

    private func handleDistributedMediaNotification(_ note: Notification) {
        let info = note.userInfo ?? [:]
        let name = info["Name"] as? String ?? ""
        let artist = info["Artist"] as? String ?? ""
        let trackID = info["Track ID"] as? String ?? ""
        let trackKey = !trackID.isEmpty ? trackID : (!name.isEmpty ? "\(artist)|\(name)" : nil)

        var playing: Bool?
        if let stateStr = info["Player State"] as? String {
            let lower = stateStr.lowercased()
            if lower == "playing" { playing = true }
            else if lower == "paused" || lower == "stopped" { playing = false }
        }

        // Apple Music reports "Total Time" in ms; Spotify reports "Duration" in seconds
        var durationSec: Double?
        if let totalMs = info["Total Time"] as? Double, totalMs > 0 {
            durationSec = totalMs / 1000.0
        } else if let totalMsInt = info["Total Time"] as? Int, totalMsInt > 0 {
            durationSec = Double(totalMsInt) / 1000.0
        } else if let dur = info["Duration"] as? Double, dur > 0 {
            durationSec = dur > 3600 ? (dur / 1000.0) : dur
        }

        _ = processMediaPlayerEvent(
            trackKey: trackKey,
            isPlaying: playing,
            totalDurationSec: durationSec,
            now: CACurrentMediaTime()
        )
    }

    /// Pure power/battery state evaluator (Charger `PWR` + Low-Battery `20%` & `10%` `#87`).
    @discardableResult
    func processPowerSnapshot(isACPower: Bool, batteryPercent: Int?) -> [MacHapticKind] {
        var emitted: [MacHapticKind] = []

        if let prevAC = lastACPowerState, prevAC != isACPower {
            emitted.append(.powerAdapterChanged(pluggedIn: isACPower))
        }
        lastACPowerState = isACPower

        if isACPower {
            // Re-arm low battery thresholds when plugged in and charging back up
            if let pct = batteryPercent {
                if pct > 22 { firedLowBattery20 = false }
                if pct > 12 { firedLowBattery10 = false }
            }
        } else if let pct = batteryPercent, pct > 0 {
            if pct <= 10 && !firedLowBattery10 {
                firedLowBattery10 = true
                firedLowBattery20 = true
                emitted.append(.lowBatteryWarning(percent: 10))
            } else if pct <= 20 && !firedLowBattery20 {
                firedLowBattery20 = true
                emitted.append(.lowBatteryWarning(percent: 20))
            } else if pct > 24 {
                firedLowBattery20 = false
                firedLowBattery10 = false
            }
        }

        for kind in emitted {
            emit(kind)
        }
        return emitted
    }

    fileprivate func handlePowerSourceChangedFromC() {
        guard let snap = Self.readSystemPowerSnapshot() else { return }
        _ = processPowerSnapshot(isACPower: snap.isACPower, batteryPercent: snap.batteryPercent)
    }

    private static func readSystemPowerSnapshot() -> (isACPower: Bool, batteryPercent: Int?)? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        var isAC = true
        var batteryPct: Int?
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let state = desc[kIOPSPowerSourceStateKey as String] as? String {
                isAC = (state == kIOPSACPowerValue as String)
            }
            if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0 {
                batteryPct = max(0, min(100, Int((Double(cur) / Double(maxCap) * 100.0).rounded())))
            }
        }
        return (isAC, batteryPct)
    }

    /// Pure `#41` removable-volume classifier (ignores internal APFS snapshots & root system volumes).
    static func isRemovableVolume(isRemovable: Bool, isEjectable: Bool, isInternal: Bool, path: String) -> Bool {
        if path == "/" || path.hasPrefix("/System") || path.hasPrefix("/private") { return false }
        if isRemovable || isEjectable { return true }
        return !isInternal && path.hasPrefix("/Volumes/")
    }

    private static func isRemovableVolumeURL(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey]
        let vals = try? url.resourceValues(forKeys: keys)
        return isRemovableVolume(
            isRemovable: vals?.volumeIsRemovable ?? false,
            isEjectable: vals?.volumeIsEjectable ?? false,
            isInternal: vals?.volumeIsInternal ?? true,
            path: url.path
        )
    }

    private static func isRemovableVolumePathOnly(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") && path != "/Volumes/Macintosh HD" && !path.hasPrefix("/Volumes/com.apple.")
    }

    private static func currentDisplayTopologySignature() -> String {
        NSScreen.screens.map { s in
            let r = s.frame
            return "\(Int(r.origin.x))x\(Int(r.origin.y)):\(Int(r.width))x\(Int(r.height))"
        }.sorted().joined(separator: "|")
    }

    // MARK: - Hardware CoreAudio & DisplayServices Listeners (V4 Parity)

    private func startHardwareListeners() {
        os_unfair_lock_lock(&stateLock)
        if isMonitoring {
            os_unfair_lock_unlock(&stateLock)
            return
        }
        isMonitoring = true
        startedAt = CACurrentMediaTime()
        os_unfair_lock_unlock(&stateLock)

        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebindDefaultOutputDevice()
        }
        defaultOutputListener = defBlock
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, queue, defBlock)
        rebindDefaultOutputDevice()

        if let dsGet = dsGetBrightness, let dsReg = dsRegister {
            let mainID = CGMainDisplayID()
            var b: Float = -1
            if dsGet(mainID, &b) == 0 {
                lastBrightness = b
            }
            watchedDisplayID = mainID
            BrightnessCallbackRegistry.shared.register(self)
            if dsReg(mainID, nil, Self.brightnessCallback) == 0 {
                brightnessRegistered = true
            }
        }

        DispatchQueue.main.async { [weak self] in
            self?.reconcileMouseEdgeMonitorOnMain()
        }
    }

    private func stopHardwareListeners() {
        os_unfair_lock_lock(&stateLock)
        let wasMonitoring = isMonitoring
        isMonitoring = false
        os_unfair_lock_unlock(&stateLock)
        guard wasMonitoring else { return }

        detachOutputVolumeListeners()
        if let defBlock = defaultOutputListener {
            var defAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, queue, defBlock)
            defaultOutputListener = nil
        }

        if brightnessRegistered, let dsUnreg = dsUnregister {
            _ = dsUnreg(watchedDisplayID, nil)
            brightnessRegistered = false
        }
        BrightnessCallbackRegistry.shared.unregister(self)
        lastVolume = -1
        lastMuted = nil
        lastBrightness = -1
    }

    private func rebindDefaultOutputDevice() {
        os_unfair_lock_lock(&stateLock)
        let active = isMonitoring
        os_unfair_lock_unlock(&stateLock)
        guard active else { return }
        detachOutputVolumeListeners()

        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown else { return }

        watchedOutputDeviceID = devID
        lastVolume = readVolume(devID)
        lastMuted = readMute(devID)

        var virtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &virtAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleVolumeChanged()
            }
            volumeListener = block
            _ = AudioObjectAddPropertyListenerBlock(devID, &virtAddr, queue, block)
        } else {
            var scalarAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: 1
            )
            if AudioObjectHasProperty(devID, &scalarAddr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.handleVolumeChanged()
                }
                volumeFallbackListener = block
                _ = AudioObjectAddPropertyListenerBlock(devID, &scalarAddr, queue, block)
            }
        }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &muteAddr) {
            let mBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleMuteChanged()
            }
            muteListener = mBlock
            _ = AudioObjectAddPropertyListenerBlock(devID, &muteAddr, queue, mBlock)
        }
    }

    private func detachOutputVolumeListeners() {
        let devID = watchedOutputDeviceID
        if devID != kAudioObjectUnknown {
            if let b = volumeListener {
                var a = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(devID, &a, queue, b)
            }
            if let b = volumeFallbackListener {
                var a = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyVolumeScalar,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: 1
                )
                _ = AudioObjectRemovePropertyListenerBlock(devID, &a, queue, b)
            }
            if let b = muteListener {
                var a = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(devID, &a, queue, b)
            }
        }
        volumeListener = nil
        volumeFallbackListener = nil
        muteListener = nil
        watchedOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    private func readVolume(_ devID: AudioDeviceID) -> Float {
        var vol: Float32 = -1
        var size = UInt32(MemoryLayout<Float32>.size)
        var virtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &virtAddr),
           AudioObjectGetPropertyData(devID, &virtAddr, 0, nil, &size, &vol) == noErr {
            return vol
        }
        var scalarAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: 1
        )
        if AudioObjectHasProperty(devID, &scalarAddr),
           AudioObjectGetPropertyData(devID, &scalarAddr, 0, nil, &size, &vol) == noErr {
            return vol
        }
        return -1
    }

    private func readMute(_ devID: AudioDeviceID) -> Bool? {
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(devID, &muteAddr),
              AudioObjectGetPropertyData(devID, &muteAddr, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    private func handleVolumeChanged() {
        os_unfair_lock_lock(&stateLock)
        let active = isMonitoring
        let startT = startedAt
        os_unfair_lock_unlock(&stateLock)
        guard active, watchedOutputDeviceID != kAudioObjectUnknown else { return }

        let now = CACurrentMediaTime()
        let newVol = readVolume(watchedOutputDeviceID)
        guard newVol >= 0 else { return }

        if lastVolume < 0 || (now - startT) < 0.20 {
            lastVolume = newVol
            return
        }
        let delta = newVol - lastVolume
        lastVolume = newVol
        guard abs(delta) >= 0.012 else { return }
        guard (now - lastVolumeFire) >= 0.040 else { return }
        lastVolumeFire = now
        emit(.volumeStep(up: delta > 0, level: newVol))
    }

    private func handleMuteChanged() {
        os_unfair_lock_lock(&stateLock)
        let active = isMonitoring
        let startT = startedAt
        os_unfair_lock_unlock(&stateLock)
        guard active, watchedOutputDeviceID != kAudioObjectUnknown else { return }

        let now = CACurrentMediaTime()
        guard let isMuted = readMute(watchedOutputDeviceID) else { return }
        if lastMuted == nil || (now - startT) < 0.20 {
            lastMuted = isMuted
            return
        }
        guard isMuted != lastMuted else { return }
        lastMuted = isMuted
        emit(.muteToggle(muted: isMuted))
    }

    fileprivate func handleBrightnessNotificationFromC() {
        queue.async { [weak self] in
            guard let self, let dsGet = self.dsGetBrightness else { return }
            os_unfair_lock_lock(&self.stateLock)
            let active = self.isMonitoring
            let startT = self.startedAt
            os_unfair_lock_unlock(&self.stateLock)
            guard active else { return }

            let now = CACurrentMediaTime()
            var newB: Float = -1
            guard dsGet(self.watchedDisplayID, &newB) == 0, newB >= 0 else { return }

            if self.lastBrightness < 0 || (now - startT) < 0.25 {
                self.lastBrightness = newB
                return
            }
            let delta = newB - self.lastBrightness
            self.lastBrightness = newB
            guard abs(delta) >= 0.014 else { return }
            guard (now - self.lastBrightnessFire) >= 0.045 else { return }
            self.lastBrightnessFire = now
            self.emit(.brightnessStep(up: delta > 0, level: newB))
        }
    }

    /// Central event gate enforcing the `#91` per-event category checklist before emitting.
    func emit(_ kind: MacHapticKind) {
        if let cat = kind.category {
            os_unfair_lock_lock(&stateLock)
            let allowed = enabledCategories.contains(cat)
            os_unfair_lock_unlock(&stateLock)
            guard allowed else { return }
        }
        let cb = onMacHaptic
        if Thread.isMainThread {
            cb?(kind)
        } else {
            DispatchQueue.main.async {
                cb?(kind)
            }
        }
    }
}

// MARK: - Palm-Cool Thermal Guard (#44 — Strictly Event-Driven, Zero Polling)

final class ThermalMonitor: @unchecked Sendable {
    var onThermalCriticalChanged: (@Sendable (Bool) -> Void)?

    private var lock = os_unfair_lock()
    private var observer: NSObjectProtocol?
    private var _isCritical: Bool

    init() {
        self._isCritical = (ProcessInfo.processInfo.thermalState == .critical)
    }

    deinit {
        stop()
    }

    var isThermalCritical: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _isCritical
    }

    func start() {
        os_unfair_lock_lock(&lock)
        if observer != nil {
            os_unfair_lock_unlock(&lock)
            return
        }
        _isCritical = (ProcessInfo.processInfo.thermalState == .critical)
        let obs = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.evaluate(state: ProcessInfo.processInfo.thermalState)
        }
        observer = obs
        let initial = _isCritical
        os_unfair_lock_unlock(&lock)
        onThermalCriticalChanged?(initial)
    }

    func stop() {
        os_unfair_lock_lock(&lock)
        let obs = observer
        observer = nil
        os_unfair_lock_unlock(&lock)
        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// Pure testable state evaluator (#44: strictly activates at `.critical` only).
    @discardableResult
    func evaluate(state: ProcessInfo.ThermalState) -> Bool {
        let nowCritical = (state == .critical)
        os_unfair_lock_lock(&lock)
        let changed = (nowCritical != _isCritical)
        _isCritical = nowCritical
        let cb = onThermalCriticalChanged
        os_unfair_lock_unlock(&lock)
        if changed {
            cb?(nowCritical)
        }
        return nowCritical
    }
}
