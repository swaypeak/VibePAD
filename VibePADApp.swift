// VibePADApp.swift
// VibePAD V3 — "acoustics you can feel"
// Native macOS Menu Bar Background App (Pure Swift, Zero Third-Party Dependencies)
//
// Features:
// - Organic animated peace-sign template menu bar icon (0 idle timers/redraws)
// - 3 live themes (Black & White, Clear neutral frosted glass, Accent Matching) via @AppStorage
// - 6 feel presets (Bass Only, Rhythm + Bass, Cinema [IMAX LFE + dialog gate], Lyrics [Velvet Voice], Full Song, Subtle)
// - Multi-finger silent Draw mode with 4-texture Apple-style dropdown (Regular, Micro-Clicks, Strings, Elastic)
// - Event-driven App Focus with dropdown (Playing Now, Apple Music, Spotify, YouTube) + Smart Per-App Preset Memory
// - Mac Haptics toggle (zero-permission Space swipes + Volume/Brightness key micro-ticks)
// - Built-in Velvet Fade-In & Ringtone Sync, Call/Low-Power/Headphones Auto-Off (zero polling)
// - 4-Finger Tap gesture toggle, ⌥⇧V global hotkey, Launch at Login, V3 version stamp

import AppKit
import AudioToolbox
import Carbon.HIToolbox
import Combine
import CoreAudio
import CoreGraphics
import Darwin
import QuartzCore
import ServiceManagement
import SwiftUI

// MARK: - App Version Constant

private let kVibePADVersionTag = "V3"

// MARK: - App Theme & Dynamic Palette

enum AppTheme: String, CaseIterable, Identifiable {
    case blackWhite = "blackWhite"
    case clear      = "clear"
    case accent     = "accent"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .blackWhite: return "Black & White"
        case .clear:      return "Clear Glass"
        case .accent:     return "System Accent"
        }
    }
}

private struct ThemePalette {
    let theme: AppTheme
    let isDark: Bool

    var textPrimary: Color {
        switch theme {
        case .blackWhite, .accent: return .white
        case .clear: return isDark ? .white : Color(white: 0.08)
        }
    }

    var textMuted: Color {
        switch theme {
        case .blackWhite, .accent: return Color(white: 0.62)
        case .clear: return isDark ? Color.white.opacity(0.70) : Color.black.opacity(0.58)
        }
    }

    var textDim: Color {
        switch theme {
        case .blackWhite, .accent: return Color(white: 0.48)
        case .clear: return isDark ? Color.white.opacity(0.54) : Color.black.opacity(0.48)
        }
    }

    var surface: Color {
        switch theme {
        case .blackWhite: return Color(white: 0.08)
        case .accent:     return Color(white: 0.09)
        case .clear:      return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
        }
    }

    var surfaceHi: Color {
        switch theme {
        case .blackWhite: return Color(white: 0.14)
        case .accent:     return Color(white: 0.15)
        case .clear:      return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
        }
    }

    var border: Color {
        switch theme {
        case .blackWhite, .accent: return Color(white: 0.18)
        case .clear: return isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
        }
    }

    var borderHi: Color {
        switch theme {
        case .blackWhite, .accent: return Color(white: 0.30)
        case .clear: return isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.22)
        }
    }

    var activeFill: Color {
        switch theme {
        case .blackWhite: return .white
        case .clear:      return isDark ? Color.white.opacity(0.92) : Color(white: 0.12)
        case .accent:     return Color.accentColor
        }
    }

    var activeInk: Color {
        switch theme {
        case .blackWhite:
            return .black
        case .clear:
            return isDark ? .black : .white
        case .accent:
            return Self.contrastingAccentInk()
        }
    }

    var inactiveKnob: Color {
        switch theme {
        case .blackWhite, .accent: return Color(white: 0.56)
        case .clear: return isDark ? Color.white.opacity(0.65) : Color.black.opacity(0.48)
        }
    }

    private static func contrastingAccentInk() -> Color {
        guard let rgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) else {
            return .white
        }
        let lum = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        return lum > 0.60 ? .black : .white
    }
}

// MARK: - Animated Peace-Sign Menu Bar Icon (Organic Motion, Zero Idle Cost)

@MainActor
private final class PeaceIconAnimator {
    private weak var button: NSStatusBarButton?
    private var timer: DispatchSourceTimer?

    private var targetEnergy: Double = 0
    private var smoothEnergy: Double = 0
    private var phase: Double = 0
    private var isActiveVisual: Bool = true
    private var isDimPaused: Bool = false

    private lazy var staticActiveImage: NSImage = renderPeace(dx: 0, dy: 0, tilt: 0, scale: 1.0, alpha: 1.0)
    private lazy var staticPausedImage: NSImage = renderPeace(dx: 0, dy: 0, tilt: 0, scale: 1.0, alpha: 0.56)
    private lazy var staticOffImage: NSImage    = renderPeace(dx: 0, dy: 0, tilt: 0, scale: 1.0, alpha: 0.36)

    init(button: NSStatusBarButton?) {
        self.button = button
    }

    func stop() {
        stopTimer()
    }

    func update(energy: Float, enabled: Bool, sleepingOrPaused: Bool) {
        isActiveVisual = enabled
        isDimPaused = sleepingOrPaused

        let clamped = (enabled && !sleepingOrPaused) ? Double(max(0, min(1, energy))) : 0.0
        targetEnergy = clamped

        if clamped > 0.015 {
            ensureTimerRunning()
        } else if timer == nil {
            applyStaticImage()
        }
    }

    private func ensureTimerRunning() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: [], queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
        t.setEventHandler { [weak self] in
            self?.step()
        }
        timer = t
        t.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func applyStaticImage() {
        if !isActiveVisual {
            button?.image = staticOffImage
        } else if isDimPaused {
            button?.image = staticPausedImage
        } else {
            button?.image = staticActiveImage
        }
    }

    private func step() {
        let dt = 0.033
        let coeff = targetEnergy > smoothEnergy ? 0.42 : 0.16
        smoothEnergy += (targetEnergy - smoothEnergy) * coeff

        if targetEnergy <= 0.01 && smoothEnergy < 0.012 {
            smoothEnergy = 0
            phase = 0
            stopTimer()
            applyStaticImage()
            return
        }

        // Coupled dual-frequency harmonic vibration: smooth & organic, settles cleanly to rest
        phase += dt * (26.0 + smoothEnergy * 24.0)
        let amp = smoothEnergy
        let dx = sin(phase) * (0.35 + amp * 1.10)
        let dy = cos(phase * 1.37) * (0.18 + amp * 0.48)
        let tilt = sin(phase * 0.71) * (0.04 + amp * 0.12)
        let scale = 1.0 + amp * 0.055

        button?.image = renderPeace(dx: dx, dy: dy, tilt: tilt, scale: scale, alpha: 1.0)
    }

    private func renderPeace(dx: Double, dy: Double, tilt: Double, scale: Double, alpha: CGFloat) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()

            ctx.translateBy(x: rect.midX + CGFloat(dx), y: rect.midY + CGFloat(dy))
            ctx.rotate(by: CGFloat(tilt))
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

            let r: CGFloat = 6.2
            let diag: CGFloat = r * 0.70710678

            ctx.setStrokeColor(NSColor.black.withAlphaComponent(alpha).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            ctx.addEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
            ctx.move(to: CGPoint(x: 0, y: r))
            ctx.addLine(to: CGPoint(x: 0, y: -r))
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: -diag, y: -diag))
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: diag, y: -diag))

            ctx.strokePath()
            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - Global Hotkey Manager (⌥⇧V via Carbon — works globally without Accessibility permission)

private final class GlobalHotKey: @unchecked Sendable {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor () -> Void

    init(keyCode: UInt32 = UInt32(kVK_ANSI_V),
         modifiers: UInt32 = UInt32(optionKey | shiftKey),
         onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        register(keyCode: keyCode, modifiers: modifiers)
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandlerRef { RemoveEventHandler(eventHandlerRef) }
    }

    private func register(keyCode: UInt32, modifiers: UInt32) {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    instance.onTrigger()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: 0x56504144, id: 1) // 'VPAD'
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }
}

// MARK: - Event-Driven Mac System Micro-Haptics Monitor (Zero Polling, Zero Extra Permissions)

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

/// Native event-driven macOS system haptic monitor requiring ZERO Accessibility / Input Monitoring
/// permissions and ZERO background polling:
/// • Volume & Mute: CoreAudio property listeners on the default output device (tracks AirPods/Speakers live)
/// • Brightness: DisplayServices native brightness notification bridge (filters Auto-Brightness micro-drifts)
/// • Desktop Spaces & App Switching: NSWorkspace notifications
final class MacHapticsMonitor: @unchecked Sendable {
    var onMacHaptic: (@Sendable (MacHapticKind) -> Void)?

    private typealias DSGetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSCallback      = @convention(c) (UnsafeMutableRawPointer?, CFDictionary?) -> Void
    private typealias DSRegister      = @convention(c) (CGDirectDisplayID, UnsafeMutableRawPointer?, DSCallback) -> Int32
    private typealias DSUnregister    = @convention(c) (CGDirectDisplayID, UnsafeMutableRawPointer?) -> Int32

    private static let brightnessCallback: DSCallback = { _, _ in
        BrightnessCallbackRegistry.shared.notifyChange()
    }

    private let queue = DispatchQueue(label: "com.vibepad.machaptics", qos: .userInteractive)
    private var isMonitoring: Bool = false
    private var startedAt: CFTimeInterval = 0

    // CoreAudio Volume & Mute state (touched only on `queue`)
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var watchedOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var volumeListener: AudioObjectPropertyListenerBlock?
    private var volumeFallbackListener: AudioObjectPropertyListenerBlock?
    private var muteListener: AudioObjectPropertyListenerBlock?
    private var lastVolume: Float = -1
    private var lastMuted: Bool?
    private var lastVolumeFire: CFTimeInterval = 0

    // DisplayServices Brightness state (touched only on `queue`)
    private var dsHandle: UnsafeMutableRawPointer?
    private var dsGetBrightness: DSGetBrightness?
    private var dsRegister: DSRegister?
    private var dsUnregister: DSUnregister?
    private var watchedDisplayID: CGDirectDisplayID = 0
    private var brightnessRegistered: Bool = false
    private var lastBrightness: Float = -1
    private var lastBrightnessFire: CFTimeInterval = 0

    // NSWorkspace Space & App Switch observers (touched only on main queue)
    private var spaceObserver: NSObjectProtocol?
    private var appObserver: NSObjectProtocol?
    private var lastSpaceFire: CFTimeInterval = 0
    private var lastAppFire: CFTimeInterval = 0
    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    init() {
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

    func start() {
        queue.async { [weak self] in
            self?.startHardwareListeners()
        }
        DispatchQueue.main.async { [weak self] in
            self?.startWorkspaceObservers()
        }
    }

    func stop() {
        queue.sync { [weak self] in
            self?.stopHardwareListeners()
        }
        stopWorkspaceObservers()
    }

    // MARK: - NSWorkspace Observers (Space Swipes & App Switches)

    private func startWorkspaceObservers() {
        guard spaceObserver == nil else { return }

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
    }

    private func stopWorkspaceObservers() {
        if let obs = spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            spaceObserver = nil
        }
        if let obs = appObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appObserver = nil
        }
    }

    // MARK: - CoreAudio Volume / Mute & DisplayServices Brightness (Zero Permissions)

    private func startHardwareListeners() {
        guard !isMonitoring else { return }
        isMonitoring = true
        startedAt = CACurrentMediaTime()

        // 1. CoreAudio Default Output Device watcher (rebinds Volume/Mute cleanly on AirPods/Speaker switches)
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

        // 2. DisplayServices Brightness change notifications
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
    }

    private func stopHardwareListeners() {
        guard isMonitoring else { return }
        isMonitoring = false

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
        guard isMonitoring else { return }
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

        // Primary: Virtual Main Volume (works on Built-in Speakers, Headphones, AirPods, Bluetooth)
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
            // Fallback: Channel 1 scalar volume for certain USB DACs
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
        guard isMonitoring, watchedOutputDeviceID != kAudioObjectUnknown else { return }
        let now = CACurrentMediaTime()
        let newVol = readVolume(watchedOutputDeviceID)
        guard newVol >= 0 else { return }

        if lastVolume < 0 || (now - startedAt) < 0.20 {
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
        guard isMonitoring, watchedOutputDeviceID != kAudioObjectUnknown else { return }
        let now = CACurrentMediaTime()
        guard let isMuted = readMute(watchedOutputDeviceID) else { return }
        if lastMuted == nil || (now - startedAt) < 0.20 {
            lastMuted = isMuted
            return
        }
        guard isMuted != lastMuted else { return }
        lastMuted = isMuted
        emit(.muteToggle(muted: isMuted))
    }

    fileprivate func handleBrightnessNotificationFromC() {
        queue.async { [weak self] in
            guard let self, self.isMonitoring, let dsGet = self.dsGetBrightness else { return }
            let now = CACurrentMediaTime()
            var newB: Float = -1
            guard dsGet(self.watchedDisplayID, &newB) == 0, newB >= 0 else { return }

            // Ignore initial registration callbacks and tiny macOS Auto-Brightness micro-drifts (< 0.014)
            if self.lastBrightness < 0 || (now - self.startedAt) < 0.25 {
                self.lastBrightness = newB
                return
            }
            // Always track raw brightness per callback so smooth macOS Auto-Brightness ramps
            // (tiny ~0.001–0.004 ambient-light steps when moving/tilting the MacBook) NEVER accumulate
            // into phantom clicks, while real keyboard Brightness Up/Down steps (>= 0.015) click cleanly!
            let delta = newB - self.lastBrightness
            self.lastBrightness = newB
            guard abs(delta) >= 0.014 else { return }
            guard (now - self.lastBrightnessFire) >= 0.045 else { return }
            self.lastBrightnessFire = now
            self.emit(.brightnessStep(up: delta > 0, level: newB))
        }
    }

    private func emit(_ kind: MacHapticKind) {
        let cb = onMacHaptic
        DispatchQueue.main.async {
            cb?(kind)
        }
    }
}

// MARK: - Shared App Controller & Unified State Machine

@MainActor
final class VibeController: ObservableObject {

    // Persisted preferences
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: "vibepad.enabled")
            if isEnabled { hapticEngine.triggerVelvetFadeIn() }
            reconcileEngineState()
        }
    }

    @Published var intensity: Double {
        didSet {
            UserDefaults.standard.set(intensity, forKey: "vibepad.intensity")
            updateEngineParams()
        }
    }

    @Published var preset: FeelPreset {
        didSet {
            UserDefaults.standard.set(preset.rawValue, forKey: "vibepad.preset")
            if !preset.usesPitchSyncVocalEngine {
                hapticEngine.stopPitchSyncVocalLoop()
            }
            syncAnalyzerConfig()
            updateEngineParams()
        }
    }

    @Published var isDrawMode: Bool = false {
        didSet {
            guard isDrawMode != oldValue else { return }
            if !isDrawMode && isEnabled { hapticEngine.triggerVelvetFadeIn() }
            reconcileEngineState()
        }
    }

    @Published var drawTexture: DrawTexture {
        didSet {
            guard drawTexture != oldValue else { return }
            UserDefaults.standard.set(drawTexture.rawValue, forKey: "vibepad.drawTexture")
            hapticEngine.setDrawTexture(drawTexture)
        }
    }

    @Published var appFocusEnabled: Bool {
        didSet {
            guard appFocusEnabled != oldValue else { return }
            UserDefaults.standard.set(appFocusEnabled, forKey: "vibepad.appFocusEnabled")
            if appFocusEnabled {
                recallPerAppPreset(for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
            } else {
                appFocusSnapshot = .empty
            }
            reconcileEngineState()
        }
    }

    @Published var appFocusTarget: AppFocusTarget {
        didSet {
            guard appFocusTarget != oldValue else { return }
            UserDefaults.standard.set(appFocusTarget.rawValue, forKey: "vibepad.appFocusTarget")
            if appFocusEnabled {
                recallPerAppPreset(for: appFocusTarget, activeLabel: nil)
                appFocusMonitor.setTarget(appFocusTarget)
            }
        }
    }

    @Published var ringtoneSyncEnabled: Bool {
        didSet {
            guard ringtoneSyncEnabled != oldValue else { return }
            UserDefaults.standard.set(ringtoneSyncEnabled, forKey: "vibepad.ringtoneSync")
            syncRingtoneMonitor()
            reconcileEngineState()
        }
    }

    @Published var headphonesOnly: Bool {
        didSet {
            guard headphonesOnly != oldValue else { return }
            UserDefaults.standard.set(headphonesOnly, forKey: "vibepad.headphonesOnly")
            syncOutputRouteMonitor()
            reconcileEngineState()
        }
    }

    @Published var macHapticsEnabled: Bool {
        didSet {
            guard macHapticsEnabled != oldValue else { return }
            UserDefaults.standard.set(macHapticsEnabled, forKey: "vibepad.macHaptics")
            syncMacHapticsMonitor()
        }
    }

    @Published var fourFingerTapEnabled: Bool {
        didSet {
            guard fourFingerTapEnabled != oldValue else { return }
            UserDefaults.standard.set(fourFingerTapEnabled, forKey: "vibepad.fourFingerTap")
            hapticEngine.setFourFingerTapEnabled(fourFingerTapEnabled && !isSystemAsleep)
        }
    }

    @Published var pauseOnCall: Bool {
        didSet {
            guard pauseOnCall != oldValue else { return }
            UserDefaults.standard.set(pauseOnCall, forKey: "vibepad.pauseOnCall")
            syncCallMonitor()
            reconcileEngineState()
        }
    }

    @Published var pauseInLowPowerMode: Bool {
        didSet {
            guard pauseInLowPowerMode != oldValue else { return }
            UserDefaults.standard.set(pauseInLowPowerMode, forKey: "vibepad.pauseInLowPowerMode")
            reconcileEngineState()
        }
    }

    @Published var launchAtLogin: Bool = false

    // Live runtime state
    @Published var captureState: CaptureState = .stopped
    @Published var isOnCall: Bool = false
    @Published var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var isHeadphonesConnected: Bool = true
    @Published var isSystemAsleep: Bool = false
    @Published var ringingProcessID: AudioObjectID? = nil
    @Published var appFocusSnapshot: AppFocusSnapshot = .empty
    @Published var liveLevel: Float = 0
    @Published var liveHz: Double = 0
    @Published var isDucked: Bool = false
    @Published var activeDrawFingers: Int = 0
    @Published var spectrumBars: [Float] = Array(repeating: 0, count: 21)
    @Published var beatFlash: Float = 0
    @Published var hardwareWarning: String?

    var onMenuBarPulse: ((Float, Bool, Bool) -> Void)?

    private let hapticEngine = HapticEngine()
    private let audioAnalyzer = AudioAnalyzer()
    private let callMonitor = CallActivityMonitor()
    private let outputRouteMonitor = OutputRouteMonitor()
    private let ringtoneMonitor = RingtoneMonitor()
    private let appFocusMonitor = AppFocusMonitor()
    private let macHapticsMonitor = MacHapticsMonitor()

    private var powerObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    // Atomic mirrors read from DSP/Draw queues
    private var paramLock = os_unfair_lock()
    private var mirrorAudioHapticsAllowed: Bool = true
    private var mirrorRingtoneActive: Bool = false
    private var mirrorIntensity: Float = 0.72
    private var mirrorPreset: FeelPreset = .bassOnly
    private var mirrorPopoverOpen: Bool = false
    private var lastUIPushTime: CFTimeInterval = 0
    private var lastMenuBarPushTime: CFTimeInterval = 0
    private var lastMenuBarWasSilent: Bool = true

    private var activeTapMode: ActiveTapMode = .none
    private var appFocusMonitorRunning: Bool = false
    private var drawRunning: Bool = false

    private enum ActiveTapMode: Equatable {
        case none
        case musicGlobal
        case appFocus([AudioObjectID])
        case ringtone(AudioObjectID)
    }

    var isPausedForCall: Bool { pauseOnCall && isOnCall }
    var isPausedForLowPower: Bool { pauseInLowPowerMode && isLowPowerMode }
    var isPausedForNoHeadphones: Bool { headphonesOnly && !isHeadphonesConnected }

    var isPausedByAutomation: Bool {
        isPausedForCall || isPausedForLowPower || isPausedForNoHeadphones || isSystemAsleep
    }

    /// True when an incoming call ringtone is actively ringing and Ringtone Sync should vibrate to it.
    var isRingtoneSyncActive: Bool {
        ringtoneSyncEnabled && ringingProcessID != nil && !isPausedForCall && !isSystemAsleep
    }

    var shouldRunMusicSync: Bool {
        !isRingtoneSyncActive && isEnabled && !isDrawMode && !isPausedByAutomation
    }

    var isWaitingForFocusedApp: Bool {
        shouldRunMusicSync && appFocusEnabled && appFocusSnapshot.processIDs.isEmpty
    }

    var shouldRunDrawMode: Bool {
        !isRingtoneSyncActive && isDrawMode && !isPausedForCall && !isPausedForLowPower && !isSystemAsleep
    }

    init() {
        let defaults = UserDefaults.standard
        let savedEnabled      = defaults.object(forKey: "vibepad.enabled") as? Bool ?? true
        let savedIntensity    = defaults.object(forKey: "vibepad.intensity") as? Double ?? 0.72
        let savedPreset       = FeelPreset.fromStored(defaults.string(forKey: "vibepad.preset"))
        let savedTexture      = DrawTexture.fromStored(defaults.string(forKey: "vibepad.drawTexture"))
        let savedAppFocusOn   = defaults.object(forKey: "vibepad.appFocusEnabled") as? Bool ?? false
        let savedAppFocusTgt  = AppFocusTarget.fromStored(defaults.string(forKey: "vibepad.appFocusTarget"))
        let savedRingtone     = true // Intrinsic background ringtone sync (no menu clutter)
        let savedHeadphones   = defaults.object(forKey: "vibepad.headphonesOnly") as? Bool ?? false
        let savedMacHaptics   = defaults.object(forKey: "vibepad.macHaptics") as? Bool ?? false
        let savedFourFinger   = defaults.object(forKey: "vibepad.fourFingerTap") as? Bool ?? false
        let savedCallPause    = defaults.object(forKey: "vibepad.pauseOnCall") as? Bool ?? true
        let savedPowerPause   = defaults.object(forKey: "vibepad.pauseInLowPowerMode") as? Bool ?? true

        self.isEnabled = savedEnabled
        self.intensity = max(0.0, min(1.0, savedIntensity))
        self.preset = savedPreset
        self.drawTexture = savedTexture
        self.appFocusEnabled = savedAppFocusOn
        self.appFocusTarget = savedAppFocusTgt
        self.ringtoneSyncEnabled = savedRingtone
        self.headphonesOnly = savedHeadphones
        self.macHapticsEnabled = savedMacHaptics
        self.fourFingerTapEnabled = savedFourFinger
        self.pauseOnCall = savedCallPause
        self.pauseInLowPowerMode = savedPowerPause
        self.hardwareWarning = hapticEngine.statusMessage
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        hapticEngine.setVelvetFadeInEnabled(true) // Built-in smooth Velvet Fade-In
        hapticEngine.setDrawTexture(savedTexture)
        syncAnalyzerConfig()
        wirePipeline()
        installSystemObservers()
        syncCallMonitor()
        syncOutputRouteMonitor()
        syncRingtoneMonitor()
        syncMacHapticsMonitor()
        hapticEngine.setFourFingerTapEnabled(savedFourFinger)
        reconcileEngineState()
    }

    func setPopoverVisible(_ visible: Bool) {
        os_unfair_lock_lock(&paramLock)
        mirrorPopoverOpen = visible
        os_unfair_lock_unlock(&paramLock)

        // Compute 21-bar FFT/Draw visualizers ONLY while the popover is actually visible!
        audioAnalyzer.setSpectrumEnabled(visible)
        hapticEngine.setDrawSpectrumEnabled(visible)

        if !visible {
            beatFlash = 0
        }
    }

    func shutdown() {
        if let o = powerObserver { NotificationCenter.default.removeObserver(o) }
        if let o = sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = wakeObserver  { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        powerObserver = nil
        sleepObserver = nil
        wakeObserver = nil

        macHapticsMonitor.stop()
        appFocusMonitor.stop()
        ringtoneMonitor.stop()
        callMonitor.stop()
        outputRouteMonitor.stop()
        audioAnalyzer.stop()
        hapticEngine.closeMotor()
    }

    // MARK: - User Actions

    func toggleEnabled(withFeedback: Bool = true) {
        if isDrawMode {
            isDrawMode = false
            if withFeedback && !isPausedForCall && !isPausedForLowPower {
                hapticEngine.playDrawConfirmation(enabled: false, intensity: Float(intensity), texture: drawTexture)
            }
            return
        }

        isEnabled.toggle()
        if withFeedback && !isPausedByAutomation && !isRingtoneSyncActive {
            hapticEngine.playMicroConfirmation(
                preset: preset,
                intensity: Float(intensity),
                turningOff: !isEnabled
            )
        }
    }

    func handleFourFingerTapToggle() {
        guard !isDrawMode && !isRingtoneSyncActive else { return }
        isEnabled.toggle()
        if !isPausedForCall && !isPausedForLowPower {
            hapticEngine.playFourFingerConfirmation(turningOn: isEnabled, intensity: Float(intensity))
        }
    }

    func toggleDrawMode() {
        isDrawMode.toggle()
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            hapticEngine.playDrawConfirmation(enabled: isDrawMode, intensity: Float(intensity), texture: drawTexture)
        }
    }

    func selectDrawTexture(_ texture: DrawTexture) {
        drawTexture = texture
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            hapticEngine.playDrawConfirmation(enabled: true, intensity: Float(intensity), texture: texture)
        }
    }

    func toggleAppFocus() {
        appFocusEnabled.toggle()
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            hapticEngine.playAppFocusConfirmation(enabled: appFocusEnabled, intensity: Float(intensity))
        }
    }

    func selectAppFocusTarget(_ target: AppFocusTarget) {
        appFocusTarget = target
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            hapticEngine.playAppFocusConfirmation(enabled: true, intensity: Float(intensity))
        }
    }

    func triggerMacHapticsPreview() {
        guard !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive else { return }
        hapticEngine.playMacHaptic(.spaceSwipe, intensity: Float(intensity))
    }

    func selectPreset(_ newPreset: FeelPreset) {
        preset = newPreset
        if appFocusEnabled {
            savePerAppPreset(newPreset, for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
        }
        if !isDrawMode && !isPausedByAutomation && !isRingtoneSyncActive {
            hapticEngine.playMicroConfirmation(preset: newPreset, intensity: Float(intensity))
        }
    }

    // MARK: - Smart Per-App Preset Memory (Zero Extra UI)

    static func focusPresetKey(for target: AppFocusTarget, activeLabel: String?) -> String {
        switch target {
        case .appleMusic: return "appleMusic"
        case .spotify:    return "spotify"
        case .youtube:    return "youtube"
        case .playingNow:
            switch activeLabel {
            case "SPOTIFY": return "spotify"
            case "MUSIC":   return "appleMusic"
            case "YOUTUBE": return "youtube"
            default:
                if let activeLabel, !activeLabel.isEmpty {
                    return "app.\(activeLabel.lowercased())"
                }
                return "playingNow"
            }
        }
    }

    private func savePerAppPreset(_ chosen: FeelPreset, for target: AppFocusTarget, activeLabel: String?) {
        let key = Self.focusPresetKey(for: target, activeLabel: activeLabel)
        UserDefaults.standard.set(chosen.rawValue, forKey: "vibepad.focusPreset.\(key)")
    }

    private func recallPerAppPreset(for target: AppFocusTarget, activeLabel: String?) {
        let key = Self.focusPresetKey(for: target, activeLabel: activeLabel)
        if let raw = UserDefaults.standard.string(forKey: "vibepad.focusPreset.\(key)") {
            let remembered = FeelPreset.fromStored(raw)
            if preset != remembered {
                preset = remembered
            }
        } else if key == "youtube" && preset != .cinema {
            // Sensible first-time Cinema default for YouTube (overridden immediately if user picks another preset)
            preset = .cinema
        }
    }

    func retryHardwareAndAudio() {
        _ = hapticEngine.openMotor()
        hardwareWarning = hapticEngine.statusMessage
        if shouldRunMusicSync || isRingtoneSyncActive {
            activeTapMode = .none
            reconcileEngineState()
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    func openAudioPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Event-Driven System Observers (Zero Polling)

    private func installSystemObservers() {
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                if wasPaused && !self.isPausedByAutomation { self.hapticEngine.triggerVelvetFadeIn() }
                self.reconcileEngineState()
            }
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSystemAsleep = true
                self.hapticEngine.setFourFingerTapEnabled(false)
                self.syncMacHapticsMonitor()
                self.reconcileEngineState()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSystemAsleep = false
                self.hapticEngine.setFourFingerTapEnabled(self.fourFingerTapEnabled)
                self.syncMacHapticsMonitor()
                self.hapticEngine.triggerVelvetFadeIn()
                self.reconcileEngineState()
            }
        }

        callMonitor.onCallStateChange = { [weak self] onCall in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isOnCall = onCall
                if wasPaused && !self.isPausedByAutomation { self.hapticEngine.triggerVelvetFadeIn() }
                self.reconcileEngineState()
            }
        }

        outputRouteMonitor.onHeadphonesStateChange = { [weak self] connected in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isHeadphonesConnected = connected
                if wasPaused && !self.isPausedByAutomation { self.hapticEngine.triggerVelvetFadeIn() }
                self.reconcileEngineState()
            }
        }

        ringtoneMonitor.onRingingProcessChange = { [weak self] ringingID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.ringingProcessID = ringingID
                if ringingID == nil && self.isEnabled {
                    self.hapticEngine.triggerVelvetFadeIn()
                }
                self.reconcileEngineState()
            }
        }

        appFocusMonitor.onFocusChange = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prevLabel = self.appFocusSnapshot.activeAppLabel
                self.appFocusSnapshot = snapshot
                if self.appFocusEnabled,
                   let newLabel = snapshot.activeAppLabel,
                   newLabel != prevLabel {
                    self.recallPerAppPreset(for: self.appFocusTarget, activeLabel: newLabel)
                }
                self.reconcileEngineState()
            }
        }

        macHapticsMonitor.onMacHaptic = { [weak self] kind in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.macHapticsEnabled,
                      !self.isPausedForCall,
                      !self.isPausedForLowPower,
                      !self.isSystemAsleep,
                      !self.isDrawMode,
                      !self.isRingtoneSyncActive else { return }
                self.hapticEngine.playMacHaptic(kind, intensity: Float(self.intensity))
            }
        }

        hapticEngine.onFourFingerTap = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleFourFingerTapToggle()
            }
        }
    }

    private func syncMacHapticsMonitor() {
        if macHapticsEnabled && !isSystemAsleep {
            macHapticsMonitor.start()
        } else {
            macHapticsMonitor.stop()
        }
    }

    private func syncAppFocusMonitor() {
        let shouldMonitor = appFocusEnabled && shouldRunMusicSync
        if shouldMonitor && !appFocusMonitorRunning {
            appFocusMonitorRunning = true
            appFocusMonitor.start(target: appFocusTarget)
        } else if !shouldMonitor && appFocusMonitorRunning {
            appFocusMonitorRunning = false
            appFocusMonitor.stop()
            appFocusSnapshot = .empty
        }
    }

    private func syncCallMonitor() {
        if pauseOnCall {
            callMonitor.start()
        } else {
            callMonitor.stop()
            isOnCall = false
        }
    }

    private func syncOutputRouteMonitor() {
        if headphonesOnly {
            isHeadphonesConnected = OutputRouteMonitor.currentDefaultIsHeadphonesOrExternal()
            outputRouteMonitor.start()
        } else {
            outputRouteMonitor.stop()
            isHeadphonesConnected = true
        }
    }

    private func syncRingtoneMonitor() {
        if ringtoneSyncEnabled {
            ringtoneMonitor.start()
        } else {
            ringtoneMonitor.stop()
            ringingProcessID = nil
        }
    }

    private func syncAnalyzerConfig() {
        if isRingtoneSyncActive {
            audioAnalyzer.configure(vocalEnabled: false, cinemaEnabled: false, ringtoneMode: true, visualMode: .ringtone)
            return
        }
        let mode: DSPVisualMode
        switch preset {
        case .lyrics:   mode = .lyrics
        case .fullSong: mode = .fullSong
        case .cinema:   mode = .cinema
        default:        mode = .bass
        }
        audioAnalyzer.configure(
            vocalEnabled: preset.needsVocalDSP,
            cinemaEnabled: preset.needsCinemaDSP,
            ringtoneMode: false,
            visualMode: mode
        )
    }

    // MARK: - Unified Engine Reconciliation

    private func updateEngineParams() {
        let allowAudio = shouldRunMusicSync
        let ringActive = isRingtoneSyncActive
        let currentInt = Float(intensity)
        let currentPre = preset

        os_unfair_lock_lock(&paramLock)
        mirrorAudioHapticsAllowed = allowAudio
        mirrorRingtoneActive = ringActive
        mirrorIntensity = currentInt
        mirrorPreset = currentPre
        os_unfair_lock_unlock(&paramLock)

        hapticEngine.setDrawIntensity(currentInt)
    }

    private func reconcileEngineState() {
        updateEngineParams()
        syncAppFocusMonitor()

        // Priority 1: Incoming Call Ringtone Vibration Sync (targeted process tap)
        if isRingtoneSyncActive, let ringPID = ringingProcessID {
            if drawRunning {
                hapticEngine.stopDrawMode()
                drawRunning = false
                activeDrawFingers = 0
            }
            if !hapticEngine.isAvailable {
                _ = hapticEngine.openMotor()
                hardwareWarning = hapticEngine.statusMessage
            }
            let targetMode = ActiveTapMode.ringtone(ringPID)
            if activeTapMode != targetMode {
                hapticEngine.resetEnvelopes()
                syncAnalyzerConfig()
                audioAnalyzer.start(targetProcessIDs: [ringPID], tapLabel: "VibePAD Ringtone Tap")
                activeTapMode = targetMode
            }
            return
        }

        // Priority 2: Multi-Finger 2-Texture Draw Mode
        if shouldRunDrawMode {
            if activeTapMode != .none {
                audioAnalyzer.stop()
                activeTapMode = .none
            }
            if !hapticEngine.isAvailable {
                _ = hapticEngine.openMotor()
                hardwareWarning = hapticEngine.statusMessage
            }
            if !drawRunning {
                hapticEngine.resetEnvelopes()
                hapticEngine.startDrawMode(intensity: Float(intensity), texture: drawTexture)
                drawRunning = true
            }
            liveLevel = 0
            liveHz = 0
            beatFlash = 0
            isDucked = false
            spectrumBars = Array(repeating: 0, count: 21)
            onMenuBarPulse?(0, true, false)
            return
        } else if drawRunning {
            hapticEngine.stopDrawMode()
            drawRunning = false
            activeDrawFingers = 0
        }

        // Priority 3: Music-Sync Mode (App Focus Process Mixdown OR Global System Audio Tap)
        if shouldRunMusicSync {
            if appFocusEnabled {
                let ids = appFocusSnapshot.processIDs
                if ids.isEmpty {
                    // Focused app is not outputting audio -> tear down audio tap completely (0.0% CPU!)
                    if activeTapMode != .none {
                        audioAnalyzer.stop()
                        activeTapMode = .none
                    }
                    hapticEngine.resetEnvelopes()
                    liveLevel = 0
                    liveHz = 0
                    isDucked = false
                    beatFlash = 0
                    spectrumBars = Array(repeating: 0, count: 21)
                    onMenuBarPulse?(0, true, true)
                } else {
                    if !hapticEngine.isAvailable {
                        _ = hapticEngine.openMotor()
                        hardwareWarning = hapticEngine.statusMessage
                    }
                    let targetMode = ActiveTapMode.appFocus(ids)
                    if activeTapMode != targetMode {
                        syncAnalyzerConfig()
                        hapticEngine.triggerVelvetFadeIn()
                        let label = appFocusSnapshot.activeAppLabel ?? appFocusTarget.title
                        audioAnalyzer.start(targetProcessIDs: ids, tapLabel: "VibePAD Focus (\(label))")
                        activeTapMode = targetMode
                    }
                }
            } else {
                if !hapticEngine.isAvailable {
                    _ = hapticEngine.openMotor()
                    hardwareWarning = hapticEngine.statusMessage
                }
                if activeTapMode != .musicGlobal {
                    syncAnalyzerConfig()
                    hapticEngine.triggerVelvetFadeIn()
                    audioAnalyzer.start(targetProcessIDs: nil, tapLabel: "VibePAD System Audio Tap")
                    activeTapMode = .musicGlobal
                }
            }
        } else {
            if activeTapMode != .none {
                audioAnalyzer.stop()
                activeTapMode = .none
            }
            hapticEngine.resetEnvelopes()
            liveLevel = 0
            liveHz = 0
            isDucked = false
            beatFlash = 0
            spectrumBars = Array(repeating: 0, count: 21)
            let pausedVisual = isEnabled && isPausedByAutomation
            onMenuBarPulse?(0, isEnabled, pausedVisual)
        }
    }

    // MARK: - Pipeline Wiring

    private func wirePipeline() {
        audioAnalyzer.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.captureState = state
                guard self.shouldRunMusicSync || self.isRingtoneSyncActive else { return }
                switch state {
                case .sleeping, .stopped, .error:
                    self.hapticEngine.stopPitchSyncVocalLoop()
                    self.liveLevel = 0
                    self.liveHz = 0
                    self.beatFlash = 0
                    self.spectrumBars = Array(repeating: 0, count: 21)
                    self.onMenuBarPulse?(0, true, state == .sleeping)
                case .active:
                    if !self.isRingtoneSyncActive {
                        self.hapticEngine.triggerVelvetFadeIn()
                    }
                    self.onMenuBarPulse?(0, true, false)
                }
            }
        }

        audioAnalyzer.onTactileFrame = { [weak self] frame in
            guard let self else { return }

            os_unfair_lock_lock(&self.paramLock)
            let ringActive    = self.mirrorRingtoneActive
            let allowed       = self.mirrorAudioHapticsAllowed
            let userIntensity = self.mirrorIntensity
            let currentPreset = self.mirrorPreset
            let popoverOpen   = self.mirrorPopoverOpen
            os_unfair_lock_unlock(&self.paramLock)

            if ringActive {
                self.hapticEngine.processRingtoneTick(frame: frame, userIntensity: userIntensity, dt: 0.010)
            } else if allowed {
                self.hapticEngine.processTick(
                    frame: frame,
                    preset: currentPreset,
                    userIntensity: userIntensity,
                    dt: 0.010
                )
            } else {
                return
            }

            let telemetry = self.hapticEngine.liveTelemetry
            let now = CACurrentMediaTime()

            let isSilentOrZero = frame.isSilent || telemetry.level < 0.015
            var pushMenuBar = false
            var pushUI = false

            os_unfair_lock_lock(&self.paramLock)
            if (now - self.lastMenuBarPushTime) >= 0.040 {
                // Skip redundant zero-energy main-thread dispatches once the menu bar icon has settled
                if !(isSilentOrZero && self.lastMenuBarWasSilent) {
                    pushMenuBar = true
                    self.lastMenuBarPushTime = now
                    self.lastMenuBarWasSilent = isSilentOrZero
                }
            }
            if popoverOpen && (now - self.lastUIPushTime) >= 0.022 {
                pushUI = true
                self.lastUIPushTime = now
            }
            os_unfair_lock_unlock(&self.paramLock)

            if pushUI || pushMenuBar {
                let cap = ringActive ? Float(0.86) : max(0.25, currentPreset.maxStrengthCap)
                let normalizedMeter = min(1.0, telemetry.level / cap)
                let onsetPeak: Float
                if ringActive {
                    onsetPeak = frame.ringtoneOnset
                } else {
                    switch currentPreset {
                    case .lyrics:
                        onsetPeak = max(frame.syllableOnset, frame.consonantEnergy * 0.45)
                    case .fullSong:
                        onsetPeak = max(frame.kickOnset, frame.syllableOnset * 0.85)
                    case .cinema:
                        onsetPeak = max(frame.cinemaImpact, frame.cinemaLFE * 0.72)
                    case .rhythmBass:
                        onsetPeak = max(frame.kickOnset, frame.rhythmOnset * 0.80)
                    case .bassOnly, .subtle:
                        onsetPeak = frame.kickOnset
                    }
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self, self.shouldRunMusicSync || self.isRingtoneSyncActive else { return }
                    if pushUI {
                        self.liveLevel = normalizedMeter
                        self.liveHz = telemetry.hz
                        self.isDucked = telemetry.ducked
                        self.spectrumBars = frame.spectrum
                        self.beatFlash = max(self.beatFlash * 0.76, onsetPeak)
                    }
                    if pushMenuBar {
                        self.onMenuBarPulse?(normalizedMeter, true, frame.isSilent)
                    }
                }
            }
        }

        hapticEngine.onDrawTelemetry = { [weak self] draw in
            guard let self else { return }
            os_unfair_lock_lock(&self.paramLock)
            let popoverOpen = self.mirrorPopoverOpen
            os_unfair_lock_unlock(&self.paramLock)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.shouldRunDrawMode else { return }
                self.onMenuBarPulse?(draw.outputLevel, true, false)
                if popoverOpen {
                    self.activeDrawFingers = draw.activeFingers
                    self.liveLevel = draw.outputLevel
                    self.liveHz = draw.frequencyHz
                    self.spectrumBars = draw.spectrum
                    self.beatFlash = max(self.beatFlash * 0.72, draw.outputLevel * 0.8)
                }
            }
        }
    }

    // MARK: - Status Readout

    var statusLabel: String {
        if hardwareWarning != nil { return "NO MOTOR" }
        if isRingtoneSyncActive {
            if liveHz >= 55 && liveLevel > 0.02 { return "RING · \(Int(liveHz.rounded())) HZ" }
            return "RINGING"
        }
        if isPausedForCall { return "ON CALL" }
        if isPausedForLowPower { return "LOW POWER" }
        if isDrawMode {
            if activeDrawFingers > 0 && liveHz >= 55 && liveLevel > 0.02 {
                return "\(activeDrawFingers)F · \(Int(liveHz.rounded())) HZ"
            }
            return activeDrawFingers > 0 ? "DRAW · \(activeDrawFingers)F" : "DRAW READY"
        }
        if !isEnabled { return "OFF" }
        if isPausedForNoHeadphones { return "SPEAKERS" }
        if isWaitingForFocusedApp { return "WAIT · \(appFocusTarget.shortBadge)" }
        let focusPrefix = appFocusEnabled ? "\(appFocusSnapshot.activeAppLabel ?? appFocusTarget.shortBadge) · " : ""
        switch captureState {
        case .stopped:  return "READY"
        case .sleeping: return "SLEEP"
        case .error:    return "PERMISSION"
        case .active:
            if isDucked { return "DUCKED" }
            if liveHz >= 55 && liveLevel > 0.02 {
                if liveHz >= 1000 {
                    return String(format: "\(focusPrefix)%.1f KHZ", liveHz / 1000.0)
                }
                return "\(focusPrefix)\(Int(liveHz.rounded())) HZ"
            }
            if appFocusEnabled {
                return "\(appFocusSnapshot.activeAppLabel ?? appFocusTarget.shortBadge)"
            }
            return preset == .lyrics ? "VOCAL WAIT" : "LISTENING"
        }
    }
}

// MARK: - Custom Theme-Aware SwiftUI Controls

private struct ThemedToggle: View {
    let isOn: Bool
    let palette: ThemePalette
    var compact: Bool = false
    var onToggle: () -> Void

    var body: some View {
        let width: CGFloat  = compact ? 34 : 44
        let height: CGFloat = compact ? 19 : 24
        let knob: CGFloat   = compact ? 13 : 18
        let pad: CGFloat    = 3

        Button(action: onToggle) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? palette.activeFill : palette.surfaceHi)
                    .overlay(
                        Capsule()
                            .strokeBorder(isOn ? palette.activeFill : palette.borderHi, lineWidth: 1)
                    )
                    .frame(width: width, height: height)

                Circle()
                    .fill(isOn ? palette.activeInk : palette.inactiveKnob)
                    .frame(width: knob, height: knob)
                    .padding(pad)
                    .shadow(color: .black.opacity(0.28), radius: 1.5, y: 0.75)
            }
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isOn)
        }
        .buttonStyle(.plain)
    }
}

private struct ThemedSlider: View {
    @Binding var value: Double
    let palette: ThemePalette
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        GeometryReader { geo in
            let trackWidth = max(1, geo.size.width)
            let clamped = max(0, min(1, value))
            let knobSize: CGFloat = isDragging ? 16 : (isHovering ? 15 : 13)
            let xPos = CGFloat(clamped) * (trackWidth - knobSize) + knobSize * 0.5

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.surfaceHi)
                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
                    .frame(height: 5)

                Capsule()
                    .fill(palette.activeFill)
                    .frame(width: max(5, xPos), height: 5)

                Circle()
                    .fill(palette.theme == .clear && !palette.isDark ? Color(white: 0.12) : Color.white)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                palette.theme == .accent ? palette.activeFill.opacity(0.85) : Color.black.opacity(0.38),
                                lineWidth: palette.theme == .accent ? 1.5 : 1
                            )
                    )
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .position(x: xPos, y: geo.size.height * 0.5)
                    .animation(.easeOut(duration: 0.12), value: isDragging)
                    .animation(.easeOut(duration: 0.12), value: isHovering)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isDragging = true
                        let pct = Double(drag.location.x / trackWidth)
                        value = max(0, min(1, pct))
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
            .onHover { hovering in
                isHovering = hovering
            }
        }
        .frame(height: 22)
    }
}

private struct ThemedCheckbox: View {
    let label: String
    let isChecked: Bool
    let palette: ThemePalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isChecked ? palette.activeFill : Color.clear)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(isChecked ? palette.activeFill : palette.borderHi, lineWidth: 1.2)
                        )
                        .frame(width: 14, height: 14)

                    if isChecked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(palette.activeInk)
                    }
                }
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isChecked ? palette.textPrimary : palette.textMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Three small circular theme buttons: Black & White, Clear, Accent Matching.
private struct ThemeSwitcherCircles: View {
    @Binding var selectedRaw: String
    let palette: ThemePalette

    var body: some View {
        HStack(spacing: 6) {
            ForEach(AppTheme.allCases) { option in
                let isSelected = (selectedRaw == option.rawValue)
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectedRaw = option.rawValue
                    }
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(
                                isSelected ? palette.textPrimary.opacity(0.92) : palette.borderHi.opacity(0.75),
                                lineWidth: isSelected ? 1.5 : 0.85
                            )
                            .frame(width: 15, height: 15)

                        switch option {
                        case .blackWhite:
                            ZStack {
                                Circle().fill(Color.black)
                                Circle()
                                    .trim(from: 0, to: 0.5)
                                    .fill(Color.white)
                                    .rotationEffect(.degrees(-45))
                            }
                            .frame(width: 9.5, height: 9.5)

                        case .clear:
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.72), Color(white: 0.65).opacity(0.28)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.5))
                                .frame(width: 9.5, height: 9.5)

                        case .accent:
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 9.5, height: 9.5)
                        }
                    }
                    .frame(width: 16, height: 16)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(option.label)
            }
        }
    }
}

private struct ModeToggleRow: View {
    let title: String
    let subtext: String
    let isOn: Bool
    let palette: ThemePalette
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 11.2, weight: .medium))
                    .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)

                Text(subtext)
                    .font(.system(size: 9.0, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: action)
        }
    }
}

/// Compact Draw row with an Apple-style capsule bubble dropdown right beside "Draw" (Regular & Micro-Clicks).
private struct DrawModeRow: View {
    let isOn: Bool
    let selectedTexture: DrawTexture
    let palette: ThemePalette
    let onSelectTexture: (DrawTexture) -> Void
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text("Draw")
                        .font(.system(size: 11.2, weight: .medium))
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)

                    // Compact Apple-style capsule dropdown bubble right beside "Draw"
                    Menu {
                        ForEach(DrawTexture.allCases) { tex in
                            Button {
                                onSelectTexture(tex)
                            } label: {
                                if tex == selectedTexture {
                                    Label(tex.title, systemImage: "checkmark")
                                } else {
                                    Text(tex.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(selectedTexture.title)
                                .font(.system(size: 9.6, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 7.5, weight: .semibold))
                        }
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(isOn ? palette.surfaceHi : palette.surface)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isOn ? palette.borderHi : palette.border, lineWidth: 0.9)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(selectedTexture.shortDescription)
                }

                Text("Feel your drawings (disables trackpad)")
                    .font(.system(size: 9.0, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: onToggle)
        }
    }
}

/// Compact App Focus row with an Apple-style capsule bubble dropdown right beside "App Focus"
/// (Playing Now, Apple Music, Spotify, YouTube).
private struct AppFocusRow: View {
    let isOn: Bool
    let selectedTarget: AppFocusTarget
    let activeAppLabel: String?
    let palette: ThemePalette
    let onSelectTarget: (AppFocusTarget) -> Void
    let onToggle: () -> Void

    private var subtextLine: String {
        if isOn, selectedTarget == .playingNow, let activeAppLabel, !activeAppLabel.isEmpty {
            let pretty: String
            switch activeAppLabel {
            case "YOUTUBE": pretty = "YouTube"
            case "MUSIC":   pretty = "Apple Music"
            case "SPOTIFY": pretty = "Spotify"
            default:        pretty = activeAppLabel.capitalized
            }
            return "Locked to \(pretty) (ignores other apps & alerts)"
        }
        return "(\(selectedTarget.shortDescription))"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text("App Focus")
                        .font(.system(size: 11.2, weight: .medium))
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)

                    Menu {
                        ForEach(AppFocusTarget.allCases) { option in
                            Button {
                                onSelectTarget(option)
                            } label: {
                                if option == selectedTarget {
                                    Label(option.title, systemImage: "checkmark")
                                } else {
                                    Text(option.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(selectedTarget.title)
                                .font(.system(size: 9.6, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 7.5, weight: .semibold))
                        }
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(isOn ? palette.surfaceHi : palette.surface)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isOn ? palette.borderHi : palette.border, lineWidth: 0.9)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(selectedTarget.shortDescription)
                }

                Text(subtextLine)
                    .font(.system(size: 9.0, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: onToggle)
        }
    }
}

// MARK: - Live Tactile Intensity Meter

private struct LiveIntensityMeter: View {
    let bars: [Float]
    let level: Float
    let beatFlash: Float
    let isVisuallyLive: Bool
    let isDrawMode: Bool
    let statusLabel: String
    let palette: ThemePalette

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                (palette.theme == .accent && isVisuallyLive ? palette.activeFill : palette.textPrimary)
                                    .opacity(isVisuallyLive ? (0.14 + Double(beatFlash) * 0.30) : 0.08),
                                lineWidth: 1
                            )
                    )

                Rectangle()
                    .fill(palette.textPrimary.opacity(0.06))
                    .frame(height: 1)
                    .padding(.horizontal, 14)

                HStack(alignment: .center, spacing: 4) {
                    ForEach(0..<bars.count, id: \.self) { idx in
                        let raw = isVisuallyLive ? bars[idx] : 0
                        let centerBias = isDrawMode
                            ? 0.85
                            : (1.0 - abs(Double(idx) - Double(bars.count - 1) / 2.0) / Double(bars.count / 2 + 1))
                        let height = max(3.0, min(36.0, CGFloat(raw) * CGFloat(21.0 + centerBias * 17.0) + (isVisuallyLive ? 3.5 : 2.5)))
                        let opacity = isVisuallyLive ? (0.26 + Double(raw) * 0.74) : 0.14

                        Capsule()
                            .fill(
                                (palette.theme == .accent && raw > 0.35 ? palette.activeFill : palette.textPrimary)
                                    .opacity(opacity)
                            )
                            .frame(width: 4, height: height)
                            .animation(.easeOut(duration: 0.065), value: height)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(height: 46)

            HStack(spacing: 10) {
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.surfaceHi)
                            .frame(height: 3)

                        Capsule()
                            .fill(palette.activeFill.opacity(isVisuallyLive ? 0.92 : 0.22))
                            .frame(width: max(0, w * CGFloat(isVisuallyLive ? level : 0)), height: 3)
                            .animation(.easeOut(duration: 0.06), value: level)
                    }
                }
                .frame(height: 3)

                Text(statusLabel)
                    .font(.system(size: 9.2, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isVisuallyLive && level > 0.02 ? palette.textPrimary : palette.textDim)
                    .frame(minWidth: 78, alignment: .trailing)
            }
        }
    }
}

// MARK: - Main Popover View

private struct VibePopoverView: View {
    @ObservedObject var controller: VibeController
    @AppStorage("vibepad.theme") private var themeRaw: String = AppTheme.blackWhite.rawValue
    @AppStorage("vibepad.drawTexture") private var storedDrawTextureRaw: String = DrawTexture.regular.rawValue
    @AppStorage("vibepad.appFocusEnabled") private var storedAppFocusEnabled: Bool = false
    @AppStorage("vibepad.appFocusTarget") private var storedAppFocusTargetRaw: String = AppFocusTarget.playingNow.rawValue
    @AppStorage("vibepad.headphonesOnly") private var storedHeadphonesOnly: Bool = false
    @AppStorage("vibepad.macHaptics") private var storedMacHaptics: Bool = false
    @AppStorage("vibepad.fourFingerTap") private var storedFourFingerTap: Bool = false
    @AppStorage("vibepad.pauseOnCall") private var storedPauseOnCall: Bool = true
    @AppStorage("vibepad.pauseInLowPowerMode") private var storedPauseInLowPower: Bool = true
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var showAbout: Bool = false

    var onThemeChange: (AppTheme) -> Void
    var onQuit: () -> Void

    private var theme: AppTheme {
        AppTheme(rawValue: themeRaw) ?? .blackWhite
    }

    private var palette: ThemePalette {
        ThemePalette(theme: theme, isDark: theme == .clear ? (systemColorScheme == .dark) : true)
    }

    private var isSleeping: Bool {
        if case .sleeping = controller.captureState { return true }
        return false
    }

    private var captureErrorMessage: String? {
        if !controller.isDrawMode && !controller.isPausedByAutomation,
           case .error(let msg) = controller.captureState {
            return msg
        }
        return nil
    }

    private var isVisuallyLive: Bool {
        if controller.isRingtoneSyncActive { return true }
        if controller.isPausedForCall || controller.isPausedForLowPower { return false }
        if controller.isDrawMode { return true }
        return controller.isEnabled && !controller.isPausedForNoHeadphones && !controller.isWaitingForFocusedApp && !isSleeping
    }

    private let topRowPresets: [FeelPreset] = [.bassOnly, .rhythmBass, .cinema]
    private let bottomRowPresets: [FeelPreset] = [.lyrics, .fullSong, .subtle]

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 1. Header: Brand + Tagline + 3 Theme Circles + Power Switch
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 8) {
                    statusDot
                    VStack(alignment: .leading, spacing: 1) {
                        Text("VibePAD")
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(0.35)
                            .foregroundStyle(palette.textPrimary)
                        Text("acoustics you can feel")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(palette.textMuted)
                    }
                }

                Spacer(minLength: 4)

                ThemeSwitcherCircles(selectedRaw: $themeRaw, palette: palette)

                ThemedToggle(
                    isOn: controller.isDrawMode ? true : controller.isEnabled,
                    palette: palette,
                    onToggle: { controller.toggleEnabled(withFeedback: true) }
                )
            }

            // 2. Live Tactile Intensity Meter
            LiveIntensityMeter(
                bars: controller.spectrumBars,
                level: controller.liveLevel,
                beatFlash: controller.beatFlash,
                isVisuallyLive: isVisuallyLive,
                isDrawMode: controller.isDrawMode,
                statusLabel: controller.statusLabel,
                palette: palette
            )

            // 3. Hardware or Permission Banner (shown only when actionable)
            if let warning = controller.hardwareWarning ?? captureErrorMessage {
                VStack(alignment: .leading, spacing: 7) {
                    Text(warning)
                        .font(.system(size: 10.2, weight: .medium))
                        .foregroundStyle(palette.textPrimary.opacity(0.84))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        if captureErrorMessage != nil {
                            Button("Open Settings") {
                                controller.openAudioPrivacySettings()
                            }
                            .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
                        }
                        Button("Retry") {
                            controller.retryHardwareAndAudio()
                        }
                        .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderHi, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            // 4. Perceptual Intensity Slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("INTENSITY")
                        .font(.system(size: 9.2, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text("\(Int((controller.intensity * 100).rounded()))%")
                        .font(.system(size: 10.8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                }

                ThemedSlider(value: $controller.intensity, palette: palette)
            }
            .opacity((controller.isEnabled || controller.isDrawMode || controller.isRingtoneSyncActive) ? 1.0 : 0.45)

            // 5. Six Feel Presets (Symmetrical 2 x 3 Grid)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("FEEL")
                        .font(.system(size: 9.2, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(
                        controller.isRingtoneSyncActive
                            ? "Syncing to incoming ringtone"
                            : (controller.isDrawMode ? controller.drawTexture.shortDescription : controller.preset.subtitle)
                    )
                    .font(.system(size: 9.8, weight: .regular))
                    .foregroundStyle(palette.textDim)
                }

                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(topRowPresets) { item in
                            presetPill(item)
                        }
                    }
                    HStack(spacing: 6) {
                        ForEach(bottomRowPresets) { item in
                            presetPill(item)
                        }
                    }
                }
            }
            .opacity(controller.isDrawMode ? 0.42 : 1.0)

            dividerLine

            // 6. Mode, Focus & Event-Driven Automation Toggles (Streamlined & Clean)
            VStack(alignment: .leading, spacing: 7.5) {
                DrawModeRow(
                    isOn: controller.isDrawMode,
                    selectedTexture: controller.drawTexture,
                    palette: palette,
                    onSelectTexture: { chosen in
                        storedDrawTextureRaw = chosen.rawValue
                        controller.selectDrawTexture(chosen)
                    },
                    onToggle: { controller.toggleDrawMode() }
                )

                AppFocusRow(
                    isOn: controller.appFocusEnabled,
                    selectedTarget: controller.appFocusTarget,
                    activeAppLabel: controller.appFocusSnapshot.activeAppLabel,
                    palette: palette,
                    onSelectTarget: { chosen in
                        storedAppFocusTargetRaw = chosen.rawValue
                        controller.selectAppFocusTarget(chosen)
                    },
                    onToggle: {
                        controller.toggleAppFocus()
                        storedAppFocusEnabled = controller.appFocusEnabled
                    }
                )

                ModeToggleRow(
                    title: "Only vibrate when headphones are connected",
                    subtext: "(Pauses automatically when using built-in speakers)",
                    isOn: storedHeadphonesOnly,
                    palette: palette,
                    action: { storedHeadphonesOnly.toggle() }
                )

                ModeToggleRow(
                    title: "Mac Haptics",
                    subtext: "(Crisp clicks on Volume, Brightness, Spaces & App Switch)",
                    isOn: storedMacHaptics,
                    palette: palette,
                    action: {
                        storedMacHaptics.toggle()
                        if storedMacHaptics {
                            controller.triggerMacHapticsPreview()
                        }
                    }
                )

                ModeToggleRow(
                    title: "4-Finger Tap to Pause/Resume",
                    subtext: "(Tap 4 fingers anywhere on the trackpad to toggle)",
                    isOn: storedFourFingerTap,
                    palette: palette,
                    action: { storedFourFingerTap.toggle() }
                )

                ModeToggleRow(
                    title: "Automatically switch off when on a call",
                    subtext: "(Pauses automatically while your mic is active on a call)",
                    isOn: storedPauseOnCall,
                    palette: palette,
                    action: { storedPauseOnCall.toggle() }
                )

                ModeToggleRow(
                    title: "Automatically switch off in Low Power Mode",
                    subtext: "(Pauses automatically when Low Power Mode is on)",
                    isOn: storedPauseInLowPower,
                    palette: palette,
                    action: { storedPauseInLowPower.toggle() }
                )
            }

            // 7. Concise Inline Expandable About Card (Zero Extra Windows)
            if showAbout {
                Text("VibePAD \(kVibePADVersionTag) by SwayPeak — built off nospeaker's Force Touch haptic engine (os6 & shiwang), engineered into acoustics you can feel.")
                    .font(.system(size: 9.8, weight: .regular))
                    .lineSpacing(1.6)
                    .foregroundStyle(palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            dividerLine

            // 8. Footer: Launch at Login + Hotkey + About + Quit + V3 Versioned Corner Credits
            VStack(alignment: .leading, spacing: 6.5) {
                HStack(alignment: .center, spacing: 8) {
                    ThemedCheckbox(
                        label: "Launch at Login",
                        isChecked: controller.launchAtLogin,
                        palette: palette,
                        action: { controller.setLaunchAtLogin(!controller.launchAtLogin) }
                    )

                    Spacer(minLength: 4)

                    Text("⌥⇧V")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textMuted)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 0.9)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .help("Global shortcut to toggle VibePAD on or off")

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showAbout.toggle()
                        }
                    } label: {
                        Text("About")
                            .font(.system(size: 10.5, weight: showAbout ? .semibold : .medium))
                            .foregroundStyle(showAbout ? palette.textPrimary : palette.textMuted)
                    }
                    .buttonStyle(.plain)

                    Button("Quit", action: onQuit)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                        .buttonStyle(.plain)
                }

                Text("\(kVibePADVersionTag) · Created by SwayPeak · Built off nospeaker (os6 & shiwang)")
                    .font(.system(size: 8.5, weight: .regular))
                    .foregroundStyle(palette.textDim.opacity(0.90))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .frame(width: 318)
        .background(popoverBackground)
        .background(PopoverWindowStyler(theme: theme))
        .preferredColorScheme(theme == .clear ? nil : .dark)
        .onAppear {
            onThemeChange(theme)
            let resolvedTexture = DrawTexture.fromStored(storedDrawTextureRaw)
            if storedDrawTextureRaw != resolvedTexture.rawValue {
                storedDrawTextureRaw = resolvedTexture.rawValue
            }
            controller.drawTexture = resolvedTexture
            let resolvedFocusTarget = AppFocusTarget.fromStored(storedAppFocusTargetRaw)
            if storedAppFocusTargetRaw != resolvedFocusTarget.rawValue {
                storedAppFocusTargetRaw = resolvedFocusTarget.rawValue
            }
            controller.appFocusTarget = resolvedFocusTarget
            controller.appFocusEnabled = storedAppFocusEnabled
            controller.headphonesOnly = storedHeadphonesOnly
            controller.macHapticsEnabled = storedMacHaptics
            controller.fourFingerTapEnabled = storedFourFingerTap
            controller.pauseOnCall = storedPauseOnCall
            controller.pauseInLowPowerMode = storedPauseInLowPower
        }
        .onChange(of: themeRaw) {
            onThemeChange(theme)
        }
        .onChange(of: storedHeadphonesOnly) { _, newVal in
            controller.headphonesOnly = newVal
        }
        .onChange(of: storedMacHaptics) { _, newVal in
            controller.macHapticsEnabled = newVal
        }
        .onChange(of: storedFourFingerTap) { _, newVal in
            controller.fourFingerTapEnabled = newVal
        }
        .onChange(of: storedPauseOnCall) { _, newVal in
            controller.pauseOnCall = newVal
        }
        .onChange(of: storedPauseInLowPower) { _, newVal in
            controller.pauseInLowPowerMode = newVal
        }
    }

    @ViewBuilder
    private var popoverBackground: some View {
        switch theme {
        case .blackWhite:
            Color.black
        case .accent:
            Color(white: 0.04)
        case .clear:
            ZStack {
                NeutralFrostedGlassView()
                (systemColorScheme == .dark
                    ? Color(white: 0.14).opacity(0.32)
                    : Color(white: 0.96).opacity(0.42))
            }
        }
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(palette.border.opacity(0.75))
            .frame(height: 1)
    }

    private func presetPill(_ item: FeelPreset) -> some View {
        let selected = (!controller.isDrawMode && controller.preset == item)
        return Button {
            if controller.isDrawMode {
                controller.isDrawMode = false
            }
            controller.selectPreset(item)
        } label: {
            Text(item.title)
                .font(.system(size: 10.6, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .foregroundStyle(selected ? palette.activeInk : palette.textMuted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6.5)
                .padding(.horizontal, 5)
                .background(
                    Capsule()
                        .fill(selected ? palette.activeFill : palette.surface)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(selected ? palette.activeFill : palette.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: selected)
    }

    @ViewBuilder
    private var statusDot: some View {
        ZStack {
            if isVisuallyLive {
                Circle()
                    .fill(palette.activeFill.opacity(0.22 + Double(controller.beatFlash) * 0.45))
                    .frame(width: 14, height: 14)
                    .scaleEffect(1.0 + CGFloat(controller.beatFlash) * 0.35)
                    .animation(.easeOut(duration: 0.08), value: controller.beatFlash)

                Circle()
                    .fill(palette.activeFill)
                    .frame(width: 7, height: 7)
            } else if controller.isEnabled && (isSleeping || controller.isPausedByAutomation || controller.isWaitingForFocusedApp) {
                Circle()
                    .strokeBorder(palette.textMuted, lineWidth: 1.5)
                    .frame(width: 8, height: 8)
            } else {
                Circle()
                    .fill(palette.textDim)
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 14, height: 14)
    }
}

private struct ThemedMiniButtonStyle: ButtonStyle {
    let inverted: Bool
    let palette: ThemePalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10.2, weight: .semibold))
            .foregroundStyle(inverted ? palette.activeInk : palette.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(inverted ? palette.activeFill : palette.surfaceHi)
            .overlay(
                Capsule().strokeBorder(inverted ? palette.activeFill : palette.borderHi, lineWidth: 1)
            )
            .clipShape(Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1.0)
    }
}

// MARK: - Neutral Frosted Glass & Popover Window Chrome Styler

private struct NeutralFrostedGlassView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .popover
        nsView.blendingMode = .behindWindow
        nsView.state = .active
        nsView.isEmphasized = false
    }
}

private struct PopoverWindowStyler: NSViewRepresentable {
    let theme: AppTheme

    func makeNSView(context: Context) -> StylerView {
        let view = StylerView()
        view.theme = theme
        return view
    }

    func updateNSView(_ nsView: StylerView, context: Context) {
        nsView.theme = theme
        nsView.applyWindowChrome()
    }

    final class StylerView: NSView {
        var theme: AppTheme = .blackWhite

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyWindowChrome()
        }

        func applyWindowChrome() {
            guard let window else { return }
            let frameView = window.contentView?.superview

            switch theme {
            case .blackWhite:
                window.backgroundColor = .black
                frameView?.wantsLayer = true
                frameView?.layer?.backgroundColor = NSColor.black.cgColor

            case .accent:
                let studioDark = NSColor(white: 0.04, alpha: 1.0)
                window.backgroundColor = studioDark
                frameView?.wantsLayer = true
                frameView?.layer?.backgroundColor = studioDark.cgColor

            case .clear:
                window.backgroundColor = .clear
                frameView?.layer?.backgroundColor = nil
            }
            frameView?.needsDisplay = true
            window.invalidateShadow()
        }
    }
}

// MARK: - App Delegate & Menu Bar Host

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: VibeController!
    private var iconAnimator: PeaceIconAnimator!
    private var hotKey: GlobalHotKey?
    private var outsideClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let appIcon = Bundle.main.image(forResource: "AppIcon") {
            NSApp.applicationIconImage = appIcon
        }

        controller = VibeController()

        // 1. Menu Bar Status Item with Animated Peace-Sign Vector Icon
        statusItem = NSStatusBar.system.statusItem(withLength: 26)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "VibePAD \(kVibePADVersionTag) — acoustics you can feel (⌥⇧V)"
        }

        iconAnimator = PeaceIconAnimator(button: statusItem.button)
        iconAnimator.update(energy: 0, enabled: controller.isEnabled, sleepingOrPaused: controller.isPausedByAutomation)

        controller.onMenuBarPulse = { [weak self] level, enabled, sleepingOrPaused in
            self?.iconAnimator.update(energy: level, enabled: enabled, sleepingOrPaused: sleepingOrPaused)
        }

        // 2. Single Auto-Sizing Popover
        let rootView = VibePopoverView(
            controller: controller,
            onThemeChange: { [weak self] theme in
                self?.applyPopoverAppearance(for: theme)
            },
            onQuit: { [weak self] in
                self?.quitApp()
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = .preferredContentSize

        popover = NSPopover()
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let initialTheme = AppTheme(rawValue: UserDefaults.standard.string(forKey: "vibepad.theme") ?? "") ?? .blackWhite
        applyPopoverAppearance(for: initialTheme)

        // 3. Global Hotkey: ⌥⇧V (Option + Shift + V)
        hotKey = GlobalHotKey { [weak self] in
            self?.controller.toggleEnabled(withFeedback: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeOutsideMonitor()
        iconAnimator?.stop()
        controller?.shutdown()
    }

    private func applyPopoverAppearance(for theme: AppTheme) {
        guard let popover else { return }
        switch theme {
        case .blackWhite, .accent:
            popover.appearance = NSAppearance(named: .darkAqua)
        case .clear:
            popover.appearance = nil
        }
    }

    // MARK: - Popover & Quick Right-Click Menu

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showQuickContextMenu(anchor: sender)
            return
        }
        togglePopover(anchor: sender)
    }

    private func togglePopover(anchor: NSStatusBarButton) {
        if popover.isShown {
            closePopover()
        } else {
            controller.setPopoverVisible(true)
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            installOutsideMonitor()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        controller.setPopoverVisible(false)
        removeOutsideMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        controller.setPopoverVisible(false)
        removeOutsideMonitor()
    }

    private func installOutsideMonitor() {
        removeOutsideMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.closePopover()
        }
    }

    private func removeOutsideMonitor() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private func showQuickContextMenu(anchor: NSStatusBarButton) {
        closePopover()
        let menu = NSMenu()

        let toggleTitle = controller.isDrawMode
            ? "Exit Draw Mode  (⌥⇧V)"
            : (controller.isEnabled ? "Turn Off VibePAD  (⌥⇧V)" : "Turn On VibePAD  (⌥⇧V)")
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let drawItem = NSMenuItem(title: "Draw Mode (\(controller.drawTexture.title))", action: #selector(menuToggleDraw), keyEquivalent: "")
        drawItem.target = self
        drawItem.state = controller.isDrawMode ? .on : .off
        menu.addItem(drawItem)

        let textureMenuItem = NSMenuItem(title: "Draw Texture", action: nil, keyEquivalent: "")
        let textureSubmenu = NSMenu()
        for tex in DrawTexture.allCases {
            let ti = NSMenuItem(title: tex.title, action: #selector(menuSelectDrawTexture(_:)), keyEquivalent: "")
            ti.target = self
            ti.representedObject = tex.rawValue
            ti.state = (controller.drawTexture == tex) ? .on : .off
            textureSubmenu.addItem(ti)
        }
        textureMenuItem.submenu = textureSubmenu
        menu.addItem(textureMenuItem)

        menu.addItem(.separator())

        for preset in FeelPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(menuSelectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = (!controller.isDrawMode && controller.preset == preset) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit VibePAD \(kVibePADVersionTag)", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        anchor.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuToggle() {
        controller.toggleEnabled(withFeedback: true)
    }

    @objc private func menuToggleDraw() {
        controller.toggleDrawMode()
    }

    @objc private func menuSelectDrawTexture(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tex = DrawTexture(rawValue: raw) else { return }
        controller.selectDrawTexture(tex)
    }

    @objc private func menuSelectPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let chosen = FeelPreset(rawValue: raw) else { return }
        if controller.isDrawMode { controller.isDrawMode = false }
        controller.selectPreset(chosen)
    }

    @objc private func quitApp() {
        iconAnimator?.stop()
        controller.shutdown()
        NSApp.terminate(nil)
    }
}

// MARK: - App Entry Point

@main
struct VibePADMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
