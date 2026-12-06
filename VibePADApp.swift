// VibePADApp.swift
// VibePAD V4 — "acoustics you can feel"
// Native macOS Menu Bar Background App (Pure Swift, Zero Third-Party Dependencies)
//
// Architecture:
// - VibeEngine: Force Touch trackpad tactile synth (6 presets, Drop-Bloom, Live Mic claps,
//   4-texture Draw, independent Mac Haptics intensity & meter, Velvet Fade-In, Ringtone Sync, 4-Finger Tap)
// - VibeLightEngine: CoreBrightness.framework MacBook keyboard lighting (Music Glow, Beat Pulse,
//   Vocal Glow, Calm Breath, Keep Soft Base Glow, Drop-Bloom, exact original brightness restoration)
// - AudioAnalyzer: Single-pass 100 Hz CoreAudio/vDSP DSP shared across both engines + Live Mic
// - VibeUpdater: Zero-background-cost one-click GitHub release updater with CryptoKit SHA-256 verification
// - Premium First-Time Setup Only walkthrough with top-right "I'll learn it myself" quick-skip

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

// MARK: - App Version & Section Constants

private let kVibePADVersionTag = "V4"
private let kFirstTimeSetupKey = "vibepad.v4.firstTimeSetupDone"

enum PopoverSection: String, CaseIterable, Identifiable {
    case trackpad        = "trackpad"
    case keyboardLighting = "keyboardLighting"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .trackpad:         return "Trackpad"
        case .keyboardLighting: return "Keyboard Lighting"
        }
    }

    var systemIcon: String {
        switch self {
        case .trackpad:         return "hand.tap"
        case .keyboardLighting: return "keyboard"
        }
    }
}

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
        case .blackWhite, .accent: return Color(white: 0.64)
        case .clear: return isDark ? Color.white.opacity(0.72) : Color.black.opacity(0.58)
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
        case .blackWhite: return .black
        case .clear:      return isDark ? .black : .white
        case .accent:     return Self.contrastingAccentInk()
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

    // NSWorkspace Space & App Switch observers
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

    private func startHardwareListeners() {
        guard !isMonitoring else { return }
        isMonitoring = true
        startedAt = CACurrentMediaTime()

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

            if self.lastBrightness < 0 || (now - self.startedAt) < 0.25 {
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

    private func emit(_ kind: MacHapticKind) {
        let cb = onMacHaptic
        DispatchQueue.main.async {
            cb?(kind)
        }
    }
}

// MARK: - Lock-Protected Cross-Thread Parameter Mirrors (True Swift 6 Sendable Safety)

private final class AtomicRuntimeMirrors: @unchecked Sendable {
    struct Snapshot: Sendable {
        var audioHapticsAllowed: Bool = true
        var keyboardAudioAllowed: Bool = false
        var ringtoneActive: Bool = false
        var intensity: Float = 0.72
        var preset: FeelPreset = .bassOnly
        var kbBrightness: Float = 0.80
        var kbMode: KeyboardLightMode = .musicGlow
        var kbSoftBase: Bool = true
        var popoverOpen: Bool = false
    }

    private var lock = os_unfair_lock()
    private var state = Snapshot()
    private var lastUIPushTime: CFTimeInterval = 0
    private var lastMenuBarPushTime: CFTimeInterval = 0
    private var lastMenuBarWasSilent: Bool = true

    func updateParams(
        audioHapticsAllowed: Bool,
        keyboardAudioAllowed: Bool,
        ringtoneActive: Bool,
        intensity: Float,
        preset: FeelPreset,
        kbBrightness: Float,
        kbMode: KeyboardLightMode,
        kbSoftBase: Bool
    ) {
        os_unfair_lock_lock(&lock)
        state.audioHapticsAllowed = audioHapticsAllowed
        state.keyboardAudioAllowed = keyboardAudioAllowed
        state.ringtoneActive = ringtoneActive
        state.intensity = intensity
        state.preset = preset
        state.kbBrightness = kbBrightness
        state.kbMode = kbMode
        state.kbSoftBase = kbSoftBase
        os_unfair_lock_unlock(&lock)
    }

    func setPopoverOpen(_ open: Bool) {
        os_unfair_lock_lock(&lock)
        state.popoverOpen = open
        os_unfair_lock_unlock(&lock)
    }

    func snapshot() -> Snapshot {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return state
    }

    func isPopoverOpen() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return state.popoverOpen
    }

    func shouldPushThrottle(now: CFTimeInterval, isSilentOrZero: Bool, popoverOpen: Bool) -> (pushUI: Bool, pushMenuBar: Bool) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        var pushMenuBar = false
        var pushUI = false
        if (now - lastMenuBarPushTime) >= 0.040 {
            if !(isSilentOrZero && lastMenuBarWasSilent) {
                pushMenuBar = true
                lastMenuBarPushTime = now
                lastMenuBarWasSilent = isSilentOrZero
            }
        }
        if popoverOpen && (now - lastUIPushTime) >= 0.022 {
            pushUI = true
            lastUIPushTime = now
        }
        return (pushUI, pushMenuBar)
    }
}

// MARK: - Shared App Controller & Dual-Engine Unified State Machine

@MainActor
final class VibeController: ObservableObject {

    // Strictly First-Time Setup Only State
    @Published var hasCompletedFirstTimeSetup: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedFirstTimeSetup, forKey: kFirstTimeSetupKey)
        }
    }
    @Published var setupAudioPermissionState: AudioPermissionCheckState = .unchecked

    enum AudioPermissionCheckState: Equatable {
        case unchecked
        case granted
        case needsPermission
    }

    // Active Popover Section
    @Published var activeSection: PopoverSection = .trackpad

    // MARK: Trackpad (VibeEngine) Persisted Preferences
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: "vibepad.enabled")
            if isEnabled { vibeEngine.triggerVelvetFadeIn() }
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
                vibeEngine.stopPitchSyncVocalLoop()
            }
            syncAnalyzerConfig()
            updateEngineParams()
        }
    }

    @Published var isDrawMode: Bool = false {
        didSet {
            guard isDrawMode != oldValue else { return }
            if !isDrawMode && isEnabled { vibeEngine.triggerVelvetFadeIn() }
            reconcileEngineState()
        }
    }

    @Published var drawTexture: DrawTexture {
        didSet {
            guard drawTexture != oldValue else { return }
            UserDefaults.standard.set(drawTexture.rawValue, forKey: "vibepad.drawTexture")
            vibeEngine.setDrawTexture(drawTexture)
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

    @Published var liveMicEnabled: Bool = false {
        didSet {
            guard liveMicEnabled != oldValue else { return }
            syncCallMonitor()
            reconcileEngineState()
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

    /// Dedicated independent intensity slider (0.0...1.0) just for Mac Haptics!
    @Published var macHapticsIntensity: Double {
        didSet {
            UserDefaults.standard.set(macHapticsIntensity, forKey: "vibepad.macHapticsIntensity")
        }
    }

    @Published var fourFingerTapEnabled: Bool {
        didSet {
            guard fourFingerTapEnabled != oldValue else { return }
            UserDefaults.standard.set(fourFingerTapEnabled, forKey: "vibepad.fourFingerTap")
            syncFourFingerTapListener()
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

    // MARK: Keyboard Lighting (VibeLightEngine) Persisted Preferences
    @Published var keyboardLightEnabled: Bool {
        didSet {
            guard keyboardLightEnabled != oldValue else { return }
            UserDefaults.standard.set(keyboardLightEnabled, forKey: "vibepad.kb.enabled")
            syncAnalyzerConfig()
            reconcileEngineState()
        }
    }

    @Published var keyboardBrightness: Double {
        didSet {
            guard abs(keyboardBrightness - oldValue) >= 0.0005 else { return }
            let clamped = max(0.0, min(1.0, keyboardBrightness))
            if clamped != keyboardBrightness {
                keyboardBrightness = clamped
                return
            }
            if !applyingExternalKeyboardBrightness {
                vibeLightEngine.setConjoinedBrightness(Float(clamped))
            }
            updateEngineParams()
            vibeLightEngine.updateCalmBreathParams(
                ceiling: Float(clamped),
                keepSoftBaseGlow: keyboardKeepSoftBase
            )
            if !shouldRunCalmBreath {
                keyboardLiveLevel = Float(clamped)
            }
        }
    }

    private var applyingExternalKeyboardBrightness: Bool = false

    @Published var keyboardLightMode: KeyboardLightMode {
        didSet {
            guard keyboardLightMode != oldValue else { return }
            UserDefaults.standard.set(keyboardLightMode.rawValue, forKey: "vibepad.kb.mode")
            syncAnalyzerConfig()
            reconcileEngineState()
        }
    }

    @Published var keyboardKeepSoftBase: Bool {
        didSet {
            guard keyboardKeepSoftBase != oldValue else { return }
            UserDefaults.standard.set(keyboardKeepSoftBase, forKey: "vibepad.kb.softBase")
            updateEngineParams()
            vibeLightEngine.updateCalmBreathParams(
                ceiling: Float(keyboardBrightness),
                keepSoftBaseGlow: keyboardKeepSoftBase
            )
        }
    }

    @Published var kbPauseOnCall: Bool {
        didSet {
            guard kbPauseOnCall != oldValue else { return }
            UserDefaults.standard.set(kbPauseOnCall, forKey: "vibepad.kb.pauseOnCall")
            syncCallMonitor()
            reconcileEngineState()
        }
    }

    @Published var kbFourFingerTapEnabled: Bool {
        didSet {
            guard kbFourFingerTapEnabled != oldValue else { return }
            UserDefaults.standard.set(kbFourFingerTapEnabled, forKey: "vibepad.kb.fourFingerTap")
            syncFourFingerTapListener()
        }
    }

    @Published var kbPauseInLowPowerMode: Bool {
        didSet {
            guard kbPauseInLowPowerMode != oldValue else { return }
            UserDefaults.standard.set(kbPauseInLowPowerMode, forKey: "vibepad.kb.pauseInLowPowerMode")
            reconcileEngineState()
        }
    }

    @Published var launchAtLogin: Bool = false

    // MARK: Live Runtime State
    @Published var captureState: CaptureState = .stopped
    @Published var isOnCall: Bool = false
    @Published var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var isHeadphonesConnected: Bool = true
    @Published var isSystemAsleep: Bool = false
    @Published var isScreenAsleep: Bool = false
    @Published var ringingProcessID: AudioObjectID? = nil
    @Published var appFocusSnapshot: AppFocusSnapshot = .empty
    @Published var isCalibratingMic: Bool = false

    // Trackpad live telemetry
    @Published var liveLevel: Float = 0
    @Published var liveHz: Double = 0
    @Published var isDucked: Bool = false
    @Published var activeDrawFingers: Int = 0
    @Published var spectrumBars: [Float] = Array(repeating: 0, count: 21)
    @Published var beatFlash: Float = 0
    @Published var dropBloomFlash: Float = 0
    @Published var clapFlash: Float = 0
    @Published var hardwareWarning: String?

    // Dedicated Mac Haptics live meter telemetry
    @Published var macHapticsMeterLevel: Float = 0
    @Published var macHapticsLastBadge: String = ""
    private var macHapticsDecayTask: Task<Void, Never>?

    // Keyboard Lighting live telemetry
    @Published var keyboardLiveLevel: Float = 0
    @Published var keyboardDropBloom: Float = 0
    @Published var keyboardHardwareWarning: String?

    // One-Click GitHub Updater state
    @Published var updateStatus: UpdateStatus = .idle
    private var updateResetTask: Task<Void, Never>?

    var onMenuBarPulse: ((Float, Bool, Bool) -> Void)?
    var onFirstTimeSetupCompleted: (() -> Void)?

    // Engines & Monitors
    private let vibeEngine = VibeEngine()
    private let vibeLightEngine = VibeLightEngine()
    private let audioAnalyzer = AudioAnalyzer()
    private let updater = VibeUpdater()
    private let callMonitor = CallActivityMonitor()
    private let outputRouteMonitor = OutputRouteMonitor()
    private let ringtoneMonitor = RingtoneMonitor()
    private let appFocusMonitor = AppFocusMonitor()
    private let macHapticsMonitor = MacHapticsMonitor()

    private var powerObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenSleepObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?

    // Lock-protected mirrors shared cleanly across DSP / Calm Breath / Draw threads
    private let mirrors = AtomicRuntimeMirrors()

    private var activeTapMode: ActiveTapMode = .none
    private var appFocusMonitorRunning: Bool = false
    private var drawRunning: Bool = false
    private var calmBreathRunning: Bool = false

    private enum ActiveTapMode: Equatable {
        case none
        case musicGlobal
        case liveMic
        case appFocus([AudioObjectID])
        case ringtone(AudioObjectID)
    }

    // MARK: Computed Automation & Active Engine States

    var isPausedForCall: Bool { pauseOnCall && isOnCall && !liveMicEnabled }
    var isPausedForLowPower: Bool { pauseInLowPowerMode && isLowPowerMode }
    var isPausedForNoHeadphones: Bool { headphonesOnly && !isHeadphonesConnected && !liveMicEnabled }

    var isPausedByAutomation: Bool {
        isPausedForCall || isPausedForLowPower || isPausedForNoHeadphones || isSystemAsleep
    }

    var isKeyboardPausedForCall: Bool { kbPauseOnCall && isOnCall && !liveMicEnabled }
    var isKeyboardPausedForLowPower: Bool { kbPauseInLowPowerMode && isLowPowerMode }
    var isKeyboardPausedByAutomation: Bool {
        isKeyboardPausedForCall || isKeyboardPausedForLowPower || isSystemAsleep || isScreenAsleep
    }

    var isRingtoneSyncActive: Bool {
        ringtoneSyncEnabled && ringingProcessID != nil && !isPausedForCall && !isSystemAsleep && !liveMicEnabled
    }

    var shouldRunMusicSync: Bool {
        !isRingtoneSyncActive && isEnabled && !isDrawMode && !isPausedByAutomation
    }

    var shouldRunDrawMode: Bool {
        !isRingtoneSyncActive && isDrawMode && !isPausedForCall && !isPausedForLowPower && !isSystemAsleep
    }

    var shouldRunKeyboardLighting: Bool {
        keyboardLightEnabled && vibeLightEngine.isAvailable && !isKeyboardPausedByAutomation
    }

    var shouldRunKeyboardAudio: Bool {
        shouldRunKeyboardLighting && keyboardLightMode.needsAudioCapture
    }

    var shouldRunCalmBreath: Bool {
        shouldRunKeyboardLighting && !keyboardLightMode.needsAudioCapture
    }

    var isWaitingForFocusedApp: Bool {
        !liveMicEnabled && (shouldRunMusicSync || shouldRunKeyboardAudio) && appFocusEnabled && appFocusSnapshot.processIDs.isEmpty
    }

    var anyEngineEnabled: Bool {
        isEnabled || isDrawMode || keyboardLightEnabled
    }

    init() {
        let defaults = UserDefaults.standard
        let savedSetupDone    = defaults.bool(forKey: kFirstTimeSetupKey)
        let savedEnabled      = defaults.object(forKey: "vibepad.enabled") as? Bool ?? true
        let savedIntensity    = defaults.object(forKey: "vibepad.intensity") as? Double ?? 0.72
        let savedPreset       = FeelPreset.fromStored(defaults.string(forKey: "vibepad.preset"))
        let savedTexture      = DrawTexture.fromStored(defaults.string(forKey: "vibepad.drawTexture"))
        let savedAppFocusOn   = defaults.object(forKey: "vibepad.appFocusEnabled") as? Bool ?? false
        let savedAppFocusTgt  = AppFocusTarget.fromStored(defaults.string(forKey: "vibepad.appFocusTarget"))
        let savedHeadphones   = defaults.object(forKey: "vibepad.headphonesOnly") as? Bool ?? false
        let savedMacHaptics   = defaults.object(forKey: "vibepad.macHaptics") as? Bool ?? false
        let savedMacHapInt    = defaults.object(forKey: "vibepad.macHapticsIntensity") as? Double ?? 0.78
        let savedFourFinger   = defaults.object(forKey: "vibepad.fourFingerTap") as? Bool ?? false
        let savedCallPause    = defaults.object(forKey: "vibepad.pauseOnCall") as? Bool ?? true
        let savedPowerPause   = defaults.object(forKey: "vibepad.pauseInLowPowerMode") as? Bool ?? true

        let savedKbEnabled    = defaults.object(forKey: "vibepad.kb.enabled") as? Bool ?? false
        let liveMacKbBright   = vibeLightEngine.isAvailable ? Double(vibeLightEngine.conjoinedBrightness) : 0.80
        let savedKbMode       = KeyboardLightMode.fromStored(defaults.string(forKey: "vibepad.kb.mode"))
        let savedKbSoftBase   = defaults.object(forKey: "vibepad.kb.softBase") as? Bool ?? true
        let savedKbFourFinger = defaults.object(forKey: "vibepad.kb.fourFingerTap") as? Bool ?? false
        let savedKbCallPause  = defaults.object(forKey: "vibepad.kb.pauseOnCall") as? Bool ?? true
        let savedKbPowerPause = defaults.object(forKey: "vibepad.kb.pauseInLowPowerMode") as? Bool ?? true

        self.hasCompletedFirstTimeSetup = savedSetupDone
        self.isEnabled = savedEnabled
        self.intensity = max(0.0, min(1.0, savedIntensity))
        self.preset = savedPreset
        self.drawTexture = savedTexture
        self.appFocusEnabled = savedAppFocusOn
        self.appFocusTarget = savedAppFocusTgt
        self.ringtoneSyncEnabled = true
        self.headphonesOnly = savedHeadphones
        self.macHapticsEnabled = savedMacHaptics
        self.macHapticsIntensity = max(0.0, min(1.0, savedMacHapInt))
        self.fourFingerTapEnabled = savedFourFinger
        self.pauseOnCall = savedCallPause
        self.pauseInLowPowerMode = savedPowerPause

        self.keyboardLightEnabled = savedKbEnabled
        self.keyboardBrightness = max(0.0, min(1.0, liveMacKbBright))
        self.keyboardLiveLevel = Float(max(0.0, min(1.0, liveMacKbBright)))
        self.keyboardLightMode = savedKbMode
        self.keyboardKeepSoftBase = savedKbSoftBase
        self.kbFourFingerTapEnabled = savedKbFourFinger
        self.kbPauseOnCall = savedKbCallPause
        self.kbPauseInLowPowerMode = savedKbPowerPause

        self.hardwareWarning = vibeEngine.statusMessage
        self.keyboardHardwareWarning = vibeLightEngine.statusMessage
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        vibeEngine.setVelvetFadeInEnabled(true)
        vibeEngine.setDrawTexture(savedTexture)
        syncAnalyzerConfig()
        wirePipeline()
        installSystemObservers()
        syncCallMonitor()
        syncOutputRouteMonitor()
        syncRingtoneMonitor()
        syncMacHapticsMonitor()
        syncFourFingerTapListener()

        // Defer live audio tap until first-time setup completes so Step 1 can cleanly explain
        // and trigger System Audio Recording Only permission!
        if savedSetupDone {
            reconcileEngineState()
        }
    }

    func setPopoverVisible(_ visible: Bool) {
        mirrors.setPopoverOpen(visible)

        audioAnalyzer.setSpectrumEnabled(visible)
        vibeEngine.setDrawSpectrumEnabled(visible)

        if visible {
            if let synced = vibeLightEngine.syncFromHardwareIfIdle() {
                applyExternalKeyboardBrightness(synced)
            }
        } else {
            beatFlash = 0
            dropBloomFlash = 0
            clapFlash = 0
        }
    }

    private func applyExternalKeyboardBrightness(_ hwValue: Float) {
        let clamped = Double(max(0.0, min(1.0, hwValue)))
        applyingExternalKeyboardBrightness = true
        keyboardBrightness = clamped
        applyingExternalKeyboardBrightness = false
    }

    func shutdown() {
        macHapticsDecayTask?.cancel()
        updateResetTask?.cancel()
        if let o = powerObserver { NotificationCenter.default.removeObserver(o) }
        if let o = sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = wakeObserver  { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = screenSleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = screenWakeObserver  { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        powerObserver = nil
        sleepObserver = nil
        wakeObserver = nil
        screenSleepObserver = nil
        screenWakeObserver = nil

        macHapticsMonitor.stop()
        appFocusMonitor.stop()
        ringtoneMonitor.stop()
        callMonitor.stop()
        outputRouteMonitor.stop()
        audioAnalyzer.stop()
        vibeLightEngine.releaseAndRestore(animated: false)
        vibeEngine.closeMotor()
    }

    // MARK: - First-Time Setup Only Actions

    func requestFirstLaunchAudioPermission() {
        let probe = AudioAnalyzer.probeSystemAudioPermission()
        setupAudioPermissionState = probe.granted ? .granted : .needsPermission
        if probe.granted {
            vibeEngine.playQuickSkipTick()
        }
    }

    func playOnboardingFeelSample() {
        vibeEngine.playWelcomeFeelSample(intensity: Float(intensity))
    }

    func playOnboardingGlowPreview() {
        vibeLightEngine.playWelcomeGlowPreview()
    }

    func completeFirstTimeSetup(skipped: Bool) {
        if skipped {
            vibeEngine.playQuickSkipTick()
        } else {
            vibeEngine.playMicroConfirmation(preset: preset, intensity: Float(intensity))
        }
        hasCompletedFirstTimeSetup = true
        onFirstTimeSetupCompleted?()
        reconcileEngineState()
    }

    // MARK: - User Actions (Trackpad, Keyboard Lighting, Live Mic, Mac Haptics, Updater)

    func toggleEnabled(withFeedback: Bool = true) {
        if isDrawMode {
            isDrawMode = false
            if withFeedback && !isPausedForCall && !isPausedForLowPower {
                vibeEngine.playDrawConfirmation(enabled: false, intensity: Float(intensity), texture: drawTexture)
            }
            return
        }

        isEnabled.toggle()
        if withFeedback && !isPausedByAutomation && !isRingtoneSyncActive {
            vibeEngine.playMicroConfirmation(
                preset: preset,
                intensity: Float(intensity),
                turningOff: !isEnabled
            )
        }
    }

    private var anyFourFingerTapEnabled: Bool {
        fourFingerTapEnabled || kbFourFingerTapEnabled
    }

    private func syncFourFingerTapListener() {
        vibeEngine.setFourFingerTapEnabled(anyFourFingerTapEnabled && !isSystemAsleep)
    }

    func toggleKeyboardLighting() {
        setKeyboardLightingEnabled(!keyboardLightEnabled)
    }

    private func setKeyboardLightingEnabled(_ turningOn: Bool) {
        if !vibeLightEngine.isAvailable {
            _ = vibeLightEngine.probeHardware()
            keyboardHardwareWarning = vibeLightEngine.statusMessage
        }
        if turningOn, vibeLightEngine.isAvailable, !vibeLightEngine.isAmbientSuppressed, keyboardBrightness < 0.05 {
            // Only lift from 0% when manually turned all the way down (never fight macOS bright-light auto-shutoff)
            keyboardBrightness = 0.85
        }
        keyboardLightEnabled = turningOn
    }

    func selectKeyboardLightMode(_ mode: KeyboardLightMode) {
        keyboardLightMode = mode
    }

    func toggleLiveMic() {
        liveMicEnabled.toggle()
        vibeEngine.playAppFocusConfirmation(enabled: liveMicEnabled, intensity: Float(intensity))
    }

    func handleFourFingerTapToggle() {
        guard !isRingtoneSyncActive else { return }

        if fourFingerTapEnabled && kbFourFingerTapEnabled {
            // Both 4-finger tap toggles are ON: 4-step cycle!
            // 1st tap: Trackpad ON -> 2nd tap: Keyboard ON -> 3rd tap: Trackpad OFF -> 4th tap: Keyboard OFF
            let trackpadOn = isEnabled || isDrawMode
            let keyboardOn = keyboardLightEnabled

            switch (trackpadOn, keyboardOn) {
            case (false, false):
                isEnabled = true
                if !isPausedForCall && !isPausedForLowPower {
                    vibeEngine.playFourFingerConfirmation(turningOn: true, intensity: Float(intensity))
                }
            case (true, false):
                setKeyboardLightingEnabled(true)
            case (true, true):
                if isDrawMode {
                    isDrawMode = false
                } else {
                    isEnabled = false
                }
                if !isPausedForCall && !isPausedForLowPower {
                    vibeEngine.playFourFingerConfirmation(turningOn: false, intensity: Float(intensity))
                }
            case (false, true):
                setKeyboardLightingEnabled(false)
            }
        } else if fourFingerTapEnabled {
            guard !isDrawMode else { return }
            isEnabled.toggle()
            if !isPausedForCall && !isPausedForLowPower {
                vibeEngine.playFourFingerConfirmation(turningOn: isEnabled, intensity: Float(intensity))
            }
        } else if kbFourFingerTapEnabled {
            toggleKeyboardLighting()
        }
    }

    func toggleDrawMode() {
        isDrawMode.toggle()
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            vibeEngine.playDrawConfirmation(enabled: isDrawMode, intensity: Float(intensity), texture: drawTexture)
        }
    }

    func selectDrawTexture(_ texture: DrawTexture) {
        drawTexture = texture
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            vibeEngine.playDrawConfirmation(enabled: true, intensity: Float(intensity), texture: texture)
        }
    }

    func toggleAppFocus() {
        appFocusEnabled.toggle()
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            vibeEngine.playAppFocusConfirmation(enabled: appFocusEnabled, intensity: Float(intensity))
        }
    }

    func selectAppFocusTarget(_ target: AppFocusTarget) {
        appFocusTarget = target
        if !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive {
            vibeEngine.playAppFocusConfirmation(enabled: true, intensity: Float(intensity))
        }
    }

    func triggerMacHapticsPreview(kind: MacHapticKind = .sliderPreview) {
        guard !isPausedForCall && !isPausedForLowPower && !isRingtoneSyncActive else { return }
        vibeEngine.playMacHaptic(kind, intensity: Float(macHapticsIntensity))
    }

    func selectPreset(_ newPreset: FeelPreset) {
        preset = newPreset
        if appFocusEnabled {
            savePerAppPreset(newPreset, for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
        }
        if !isDrawMode && !isPausedByAutomation && !isRingtoneSyncActive {
            vibeEngine.playMicroConfirmation(preset: newPreset, intensity: Float(intensity))
        }
    }

    func checkForUpdates() {
        guard !updateStatus.isBusy else { return }
        updateResetTask?.cancel()

        updater.checkAndUpdate(
            onStatus: { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.updateStatus = status
                    switch status {
                    case .upToDate:
                        self.vibeEngine.playUpdaterConfirmation(foundUpdate: false)
                        self.scheduleUpdateStatusReset(afterSeconds: 3.5)
                    case .downloading:
                        self.vibeEngine.playUpdaterConfirmation(foundUpdate: true)
                    case .failed:
                        self.scheduleUpdateStatusReset(afterSeconds: 4.0)
                    default:
                        break
                    }
                }
            },
            onPrepareForRelaunch: { [weak self] in
                self?.shutdown()
            }
        )
    }

    private func scheduleUpdateStatusReset(afterSeconds delay: Double) {
        updateResetTask?.cancel()
        updateResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.updateStatus.isBusy else { return }
            self.updateStatus = .idle
        }
    }

    // MARK: - Smart Per-App Preset Memory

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
            preset = .cinema
        }
    }

    func retryHardwareAndAudio() {
        _ = vibeEngine.openMotor()
        hardwareWarning = vibeEngine.statusMessage
        _ = vibeLightEngine.probeHardware()
        keyboardHardwareWarning = vibeLightEngine.statusMessage
        activeTapMode = .none
        reconcileEngineState()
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

    func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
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
                if wasPaused && !self.isPausedByAutomation { self.vibeEngine.triggerVelvetFadeIn() }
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
                self.vibeEngine.setFourFingerTapEnabled(false)
                self.vibeLightEngine.handleSystemOrDisplaySleep()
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
                self.isScreenAsleep = false
                self.vibeLightEngine.handleSystemOrDisplayWake()
                self.syncFourFingerTapListener()
                self.syncMacHapticsMonitor()
                self.vibeEngine.triggerVelvetFadeIn()
                self.reconcileEngineState()
            }
        }

        screenSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScreenAsleep = true
                self.vibeLightEngine.handleSystemOrDisplaySleep()
                self.reconcileEngineState()
            }
        }

        screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScreenAsleep = false
                self.vibeLightEngine.handleSystemOrDisplayWake()
                self.reconcileEngineState()
            }
        }

        callMonitor.onCallStateChange = { [weak self] onCall in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isOnCall = onCall
                if wasPaused && !self.isPausedByAutomation { self.vibeEngine.triggerVelvetFadeIn() }
                self.reconcileEngineState()
            }
        }

        outputRouteMonitor.onHeadphonesStateChange = { [weak self] connected in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isHeadphonesConnected = connected
                if wasPaused && !self.isPausedByAutomation { self.vibeEngine.triggerVelvetFadeIn() }
                self.reconcileEngineState()
            }
        }

        ringtoneMonitor.onRingingProcessChange = { [weak self] ringingID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.ringingProcessID = ringingID
                if ringingID == nil && self.isEnabled {
                    self.vibeEngine.triggerVelvetFadeIn()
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
                      !self.isRingtoneSyncActive else { return }
                self.vibeEngine.playMacHaptic(kind, intensity: Float(self.macHapticsIntensity))
            }
        }

        let mirrorsRef = self.mirrors
        vibeEngine.onMacHapticPulse = { [weak self] pulseLevel, _, badge in
            guard mirrorsRef.isPopoverOpen() else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.macHapticsMeterLevel = max(0.14, min(1.0, pulseLevel))
                self.macHapticsLastBadge = badge
                self.macHapticsDecayTask?.cancel()
                self.macHapticsDecayTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.macHapticsMeterLevel = 0
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard !Task.isCancelled else { return }
                    self.macHapticsLastBadge = ""
                }
            }
        }

        vibeEngine.onFourFingerTap = { [weak self] in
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
        let shouldMonitor = !liveMicEnabled && appFocusEnabled && (shouldRunMusicSync || shouldRunKeyboardAudio)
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
        let needCallWatch = (pauseOnCall || kbPauseOnCall) && !liveMicEnabled
        if needCallWatch {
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
        let needVocal = (shouldRunMusicSync && preset.needsVocalDSP) || (shouldRunKeyboardAudio && keyboardLightMode.needsVocalDSP)
        let needCinema = shouldRunMusicSync && preset.needsCinemaDSP
        let mode: DSPVisualMode
        switch preset {
        case .lyrics:   mode = .lyrics
        case .fullSong: mode = .fullSong
        case .cinema:   mode = .cinema
        default:        mode = .bass
        }
        audioAnalyzer.configure(
            vocalEnabled: needVocal,
            cinemaEnabled: needCinema,
            ringtoneMode: false,
            visualMode: mode
        )
    }

    // MARK: - Unified Dual-Engine Reconciliation (Single Audio Tap Shared Cleanly)

    private func updateEngineParams() {
        let currentInt = Float(intensity)
        let focusAllowsAudio = !isWaitingForFocusedApp
        mirrors.updateParams(
            audioHapticsAllowed: shouldRunMusicSync && focusAllowsAudio,
            keyboardAudioAllowed: shouldRunKeyboardAudio && focusAllowsAudio,
            ringtoneActive: isRingtoneSyncActive,
            intensity: currentInt,
            preset: preset,
            kbBrightness: Float(keyboardBrightness),
            kbMode: keyboardLightMode,
            kbSoftBase: keyboardKeepSoftBase
        )
        vibeEngine.setDrawIntensity(currentInt)
    }

    private func reconcileEngineState() {
        // Never activate audio capture before first-time setup finishes
        guard hasCompletedFirstTimeSetup else {
            if activeTapMode != .none {
                audioAnalyzer.stop()
                activeTapMode = .none
            }
            if calmBreathRunning {
                vibeLightEngine.releaseAndRestore(animated: false)
                calmBreathRunning = false
            }
            return
        }

        updateEngineParams()
        syncAnalyzerConfig()
        syncAppFocusMonitor()

        // 1. Reconcile VibeLightEngine ownership & Calm Breath mode
        if shouldRunCalmBreath {
            if !calmBreathRunning {
                vibeLightEngine.startCalmBreathLoop(
                    ceiling: Float(keyboardBrightness),
                    keepSoftBaseGlow: keyboardKeepSoftBase
                )
                calmBreathRunning = true
            }
        } else {
            let wasCalmBreath = calmBreathRunning
            if calmBreathRunning {
                vibeLightEngine.stopCalmBreathLoop()
                calmBreathRunning = false
            }
            if shouldRunKeyboardAudio {
                vibeLightEngine.beginOwnershipIfNeeded()
                if wasCalmBreath {
                    vibeLightEngine.settleToUserBrightness()
                    keyboardLiveLevel = Float(keyboardBrightness)
                }
            } else {
                if !isSystemAsleep && !isScreenAsleep {
                    vibeLightEngine.releaseAndRestore(animated: true)
                }
                keyboardLiveLevel = Float(keyboardBrightness)
                keyboardDropBloom = 0
            }
        }

        // 2. Reconcile Draw Mode (can coexist cleanly with Keyboard Calm Breath or Keyboard Audio!)
        if shouldRunDrawMode {
            if !vibeEngine.isAvailable {
                _ = vibeEngine.openMotor()
                hardwareWarning = vibeEngine.statusMessage
            }
            if !drawRunning {
                vibeEngine.resetEnvelopes()
                vibeEngine.startDrawMode(intensity: Float(intensity), texture: drawTexture)
                drawRunning = true
            }
        } else if drawRunning {
            vibeEngine.stopDrawMode()
            drawRunning = false
            activeDrawFingers = 0
        }

        // 3. Reconcile Single Shared AudioAnalyzer Stream (Ringtone > Live Mic > App Focus > System Audio)
        let targetTap: ActiveTapMode
        let tapLabel: String

        if isRingtoneSyncActive, let ringPID = ringingProcessID {
            if !vibeEngine.isAvailable {
                _ = vibeEngine.openMotor()
                hardwareWarning = vibeEngine.statusMessage
            }
            targetTap = .ringtone(ringPID)
            tapLabel = "VibePAD Ringtone Tap"
        } else if liveMicEnabled && (shouldRunMusicSync || shouldRunKeyboardAudio) {
            if shouldRunMusicSync && !vibeEngine.isAvailable {
                _ = vibeEngine.openMotor()
                hardwareWarning = vibeEngine.statusMessage
            }
            targetTap = .liveMic
            tapLabel = "VibePAD Live Mic"
        } else if shouldRunMusicSync || shouldRunKeyboardAudio {
            if shouldRunMusicSync && !vibeEngine.isAvailable {
                _ = vibeEngine.openMotor()
                hardwareWarning = vibeEngine.statusMessage
            }
            if appFocusEnabled {
                let ids = appFocusSnapshot.processIDs
                if ids.isEmpty {
                    // Focused app isn't playing: pause shared audio tap for BOTH Trackpad & Keyboard Lighting!
                    targetTap = .none
                    tapLabel = ""
                    if shouldRunKeyboardAudio {
                        vibeLightEngine.settleToUserBrightness()
                        keyboardLiveLevel = Float(keyboardBrightness)
                        keyboardDropBloom = 0
                    }
                } else {
                    targetTap = .appFocus(ids)
                    let appLabel = appFocusSnapshot.activeAppLabel ?? appFocusTarget.title
                    tapLabel = "VibePAD Focus (\(appLabel))"
                }
            } else {
                targetTap = .musicGlobal
                tapLabel = "VibePAD System Audio Tap"
            }
        } else {
            targetTap = .none
            tapLabel = ""
        }

        if targetTap != activeTapMode {
            switch targetTap {
            case .none:
                audioAnalyzer.stop()
                vibeEngine.resetEnvelopes()
                isCalibratingMic = false
                if !drawRunning {
                    liveLevel = 0
                    liveHz = 0
                    isDucked = false
                    beatFlash = 0
                    dropBloomFlash = 0
                    clapFlash = 0
                    spectrumBars = Array(repeating: 0, count: 21)
                }

            case .liveMic:
                syncAnalyzerConfig()
                vibeEngine.triggerVelvetFadeIn()
                isCalibratingMic = true
                audioAnalyzer.startLiveMic()

            case .ringtone(let pid):
                vibeEngine.resetEnvelopes()
                syncAnalyzerConfig()
                isCalibratingMic = false
                audioAnalyzer.start(targetProcessIDs: [pid], tapLabel: tapLabel)

            case .appFocus(let ids):
                syncAnalyzerConfig()
                vibeEngine.triggerVelvetFadeIn()
                isCalibratingMic = false
                audioAnalyzer.start(targetProcessIDs: ids, tapLabel: tapLabel)

            case .musicGlobal:
                syncAnalyzerConfig()
                vibeEngine.triggerVelvetFadeIn()
                isCalibratingMic = false
                audioAnalyzer.start(targetProcessIDs: nil, tapLabel: tapLabel)
            }
            activeTapMode = targetTap
        }

        // 4. Refresh menu bar visual state when idle/paused or running non-audio Draw/Calm Breath
        if targetTap == .none && !drawRunning && !calmBreathRunning {
            let pausedVis = (isEnabled && isPausedByAutomation) || (keyboardLightEnabled && isKeyboardPausedByAutomation) || isWaitingForFocusedApp
            onMenuBarPulse?(0, anyEngineEnabled, pausedVis)
        } else if targetTap == .none && (drawRunning || calmBreathRunning) {
            onMenuBarPulse?(0, true, false)
        }
    }

    // MARK: - Single-Pass Dual-Engine Pipeline Wiring

    private func wirePipeline() {
        audioAnalyzer.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.captureState = state
                switch state {
                case .sleeping, .stopped, .error:
                    self.vibeEngine.stopPitchSyncVocalLoop()
                    self.isCalibratingMic = false
                    if !self.drawRunning {
                        self.liveLevel = 0
                        self.liveHz = 0
                        self.beatFlash = 0
                        self.dropBloomFlash = 0
                        self.clapFlash = 0
                        self.spectrumBars = Array(repeating: 0, count: 21)
                    }
                    if self.shouldRunKeyboardAudio {
                        self.vibeLightEngine.settleToUserBrightness()
                        self.keyboardLiveLevel = Float(self.keyboardBrightness)
                        self.keyboardDropBloom = 0
                    }
                    if !self.drawRunning && !self.calmBreathRunning {
                        self.onMenuBarPulse?(0, self.anyEngineEnabled, state == .sleeping)
                    }
                case .active:
                    if !self.isRingtoneSyncActive {
                        self.vibeEngine.triggerVelvetFadeIn()
                    }
                    self.onMenuBarPulse?(0, true, false)
                }
            }
        }

        let mirrors = self.mirrors
        let vibeEng = self.vibeEngine
        let lightEng = self.vibeLightEngine

        audioAnalyzer.onTactileFrame = { [weak self] frame in
            let snap = mirrors.snapshot()
            let ringActive    = snap.ringtoneActive
            let allowTrackpad = snap.audioHapticsAllowed
            let allowKbLight  = snap.keyboardAudioAllowed
            let userIntensity = snap.intensity
            let currentPreset = snap.preset
            let kbBrightness  = snap.kbBrightness
            let kbMode        = snap.kbMode
            let kbSoftBase    = snap.kbSoftBase
            let popoverOpen   = snap.popoverOpen

            // 1. Drive VibeLightEngine FIRST (~0.0002 ms XPC) so keyboard lighting launches
            //    with zero jitter right as Force Touch SPI actuation begins!
            if allowKbLight {
                lightEng.processAudioTick(
                    frame: frame,
                    mode: kbMode,
                    ceiling: kbBrightness,
                    keepSoftBaseGlow: kbSoftBase,
                    dt: 0.010
                )
            }

            // 2. Drive VibeEngine (Trackpad Force Touch actuation)
            if ringActive {
                vibeEng.processRingtoneTick(frame: frame, userIntensity: userIntensity, dt: 0.010)
            } else if allowTrackpad {
                vibeEng.processTick(
                    frame: frame,
                    preset: currentPreset,
                    userIntensity: userIntensity,
                    dt: 0.010
                )
            }

            guard ringActive || allowTrackpad || allowKbLight else { return }

            let trackTelemetry = (ringActive || allowTrackpad) ? vibeEng.liveTelemetry : (hz: 0.0, level: Float(0), ducked: false, dropBloom: Float(0))
            let kbTelemetry = allowKbLight ? lightEng.liveTelemetry : (level: Float(0), dropBloom: Float(0))
            let now = CACurrentMediaTime()

            let cap = ringActive ? Float(0.86) : max(0.25, currentPreset.maxStrengthCap)
            let trackMeter = min(1.0, trackTelemetry.level / cap)
            let kbMeter = kbBrightness > 0.01 ? min(1.0, kbTelemetry.level / max(0.05, kbBrightness)) : 0
            let combinedPulse = max(trackMeter, kbMeter * 0.85)
            let isSilentOrZero = frame.isSilent || combinedPulse < 0.015

            let throttle = mirrors.shouldPushThrottle(now: now, isSilentOrZero: isSilentOrZero, popoverOpen: popoverOpen)

            if throttle.pushUI || throttle.pushMenuBar {
                let onsetPeak: Float
                if ringActive {
                    onsetPeak = frame.ringtoneOnset
                } else {
                    switch currentPreset {
                    case .lyrics:     onsetPeak = max(frame.syllableOnset, frame.consonantEnergy * 0.45)
                    case .fullSong:   onsetPeak = max(frame.kickOnset, frame.syllableOnset * 0.85)
                    case .cinema:     onsetPeak = max(frame.cinemaImpact, frame.cinemaLFE * 0.72)
                    case .rhythmBass: onsetPeak = max(frame.kickOnset, frame.rhythmOnset * 0.80)
                    case .bassOnly, .subtle: onsetPeak = frame.kickOnset
                    }
                }
                let clapNow = frame.clapOnset
                let calibratingNow = frame.isCalibratingMic
                let pushUI = throttle.pushUI
                let pushMenuBar = throttle.pushMenuBar

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if pushUI {
                        self.isCalibratingMic = calibratingNow
                        if allowTrackpad || ringActive {
                            self.liveLevel = trackMeter
                            self.liveHz = trackTelemetry.hz
                            self.isDucked = trackTelemetry.ducked
                            self.spectrumBars = frame.spectrum
                            self.beatFlash = max(self.beatFlash * 0.76, max(onsetPeak, clapNow))
                            self.dropBloomFlash = max(self.dropBloomFlash * 0.86, trackTelemetry.dropBloom)
                            self.clapFlash = max(self.clapFlash * 0.72, clapNow)
                        }
                        if allowKbLight {
                            self.keyboardLiveLevel = kbTelemetry.level
                            self.keyboardDropBloom = kbTelemetry.dropBloom
                        }
                    }
                    if pushMenuBar {
                        self.onMenuBarPulse?(combinedPulse, true, frame.isSilent)
                    }
                }
            }
        }

        vibeLightEngine.onExternalBrightnessChange = { [weak self] newHwBrightness in
            Task { @MainActor [weak self] in
                self?.applyExternalKeyboardBrightness(newHwBrightness)
            }
        }

        vibeLightEngine.onCalmBreathTelemetry = { [weak self] level in
            guard mirrors.isPopoverOpen() else { return }
            Task { @MainActor [weak self] in
                guard let self, self.shouldRunCalmBreath else { return }
                self.keyboardLiveLevel = level
                self.keyboardDropBloom = 0
            }
        }

        vibeEngine.onDrawTelemetry = { [weak self] draw in
            let popoverOpen = mirrors.isPopoverOpen()
            Task { @MainActor [weak self] in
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

    // MARK: - Section Status Readouts

    var trackpadStatusLabel: String {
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
        if liveMicEnabled && isCalibratingMic { return "CALIBRATING" }

        let prefix: String
        if liveMicEnabled {
            prefix = clapFlash > 0.35 ? "CLAP · " : "MIC · "
        } else if appFocusEnabled {
            prefix = "\(appFocusSnapshot.activeAppLabel ?? appFocusTarget.shortBadge) · "
        } else {
            prefix = ""
        }

        switch captureState {
        case .stopped:  return "READY"
        case .sleeping: return "SLEEP"
        case .error:    return "PERMISSION"
        case .active:
            if isDucked { return "DUCKED" }
            if liveHz >= 55 && liveLevel > 0.02 {
                if liveHz >= 1000 {
                    return String(format: "\(prefix)%.1f KHZ", liveHz / 1000.0)
                }
                return "\(prefix)\(Int(liveHz.rounded())) HZ"
            }
            if liveMicEnabled { return "LIVE MIC" }
            if appFocusEnabled {
                return "\(appFocusSnapshot.activeAppLabel ?? appFocusTarget.shortBadge)"
            }
            return preset == .lyrics ? "VOCAL WAIT" : "LISTENING"
        }
    }

    var keyboardStatusLabel: String {
        if keyboardHardwareWarning != nil { return "NO BACKLIGHT" }
        let macPct = Int((keyboardBrightness * 100).rounded())
        if !keyboardLightEnabled { return "MAC · \(macPct)%" }
        if isKeyboardPausedForCall { return "ON CALL" }
        if isKeyboardPausedForLowPower { return "LOW POWER" }
        if isScreenAsleep || isSystemAsleep { return "SLEEP" }
        if !keyboardLightMode.needsAudioCapture {
            return "BREATH · \(Int((keyboardLiveLevel * 100).rounded()))%"
        }
        if isWaitingForFocusedApp { return "WAIT · \(appFocusTarget.shortBadge)" }
        if liveMicEnabled && isCalibratingMic { return "CALIBRATING" }
        switch captureState {
        case .stopped:  return "READY · \(macPct)%"
        case .sleeping: return "READY · \(macPct)%"
        case .error:    return "PERMISSION"
        case .active:
            let pct = Int((keyboardLiveLevel * 100).rounded())
            if keyboardDropBloom > 0.35 { return "BLOOM · \(pct)%" }
            if liveMicEnabled { return "MIC · \(pct)%" }
            return "\(pct)% GLOW"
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
    var compact: Bool = false
    var onEditingEnded: (() -> Void)? = nil
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        GeometryReader { geo in
            let trackWidth = max(1, geo.size.width)
            let clamped = max(0, min(1, value))
            let baseKnob: CGFloat = compact ? 11 : 13
            let knobSize: CGFloat = isDragging ? (baseKnob + 3) : (isHovering ? (baseKnob + 2) : baseKnob)
            let trackH: CGFloat   = compact ? 4 : 5
            let xPos = CGFloat(clamped) * (trackWidth - knobSize) + knobSize * 0.5

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.surfaceHi)
                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
                    .frame(height: trackH)

                Capsule()
                    .fill(palette.activeFill)
                    .frame(width: max(trackH, xPos), height: trackH)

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
                        onEditingEnded?()
                    }
            )
            .onHover { hovering in
                isHovering = hovering
            }
        }
        .frame(height: compact ? 18 : 22)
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
                    .font(.system(size: 10.8, weight: .medium))
                    .foregroundStyle(isChecked ? palette.textPrimary : palette.textMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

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
            VStack(alignment: .leading, spacing: 1.2) {
                Text(title)
                    .font(.system(size: 11.0, weight: .medium))
                    .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)

                Text(subtext)
                    .font(.system(size: 8.8, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: action)
        }
    }
}

private struct DrawModeRow: View {
    let isOn: Bool
    let selectedTexture: DrawTexture
    let palette: ThemePalette
    let onSelectTexture: (DrawTexture) -> Void
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 7) {
                    Text("Draw")
                        .font(.system(size: 11.0, weight: .medium))
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)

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
                                .font(.system(size: 9.4, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 7.2, weight: .semibold))
                        }
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(isOn ? palette.surfaceHi : palette.surface))
                        .overlay(Capsule().strokeBorder(isOn ? palette.borderHi : palette.border, lineWidth: 0.9))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(selectedTexture.shortDescription)
                }

                Text("Feel your drawings (disables trackpad)")
                    .font(.system(size: 8.8, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: onToggle)
        }
    }
}

private struct AppFocusRow: View {
    let isOn: Bool
    let selectedTarget: AppFocusTarget
    let activeAppLabel: String?
    let dimmed: Bool
    let palette: ThemePalette
    let onSelectTarget: (AppFocusTarget) -> Void
    let onToggle: () -> Void

    private var subtextLine: String {
        if dimmed {
            return "(Bypassed while Live Mic is active)"
        }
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
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 7) {
                    Text("App Focus")
                        .font(.system(size: 11.0, weight: .medium))
                        .foregroundStyle(isOn && !dimmed ? palette.textPrimary : palette.textMuted)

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
                                .font(.system(size: 9.4, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 7.2, weight: .semibold))
                        }
                        .foregroundStyle(isOn && !dimmed ? palette.textPrimary : palette.textMuted)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(isOn && !dimmed ? palette.surfaceHi : palette.surface))
                        .overlay(Capsule().strokeBorder(isOn && !dimmed ? palette.borderHi : palette.border, lineWidth: 0.9))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(selectedTarget.shortDescription)
                }

                Text(subtextLine)
                    .font(.system(size: 8.8, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: onToggle)
        }
        .opacity(dimmed ? 0.50 : 1.0)
    }
}

/// Dedicated Mac Haptics card with its OWN independent Intensity Slider & Live Pulse Meter!
private struct MacHapticsDedicatedCard: View {
    let isOn: Bool
    @Binding var intensity: Double
    let meterLevel: Float
    let lastBadge: String
    let palette: ThemePalette
    let onToggle: () -> Void
    let onPreview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 1.2) {
                    Text("Mac Haptics")
                        .font(.system(size: 11.0, weight: .medium))
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textMuted)
                    Text("(Volume, Brightness, Mute, Spaces & App Switch)")
                        .font(.system(size: 8.6, weight: .regular))
                        .foregroundStyle(palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                ThemedToggle(isOn: isOn, palette: palette, compact: true, onToggle: onToggle)
            }

            // Separate Mac Haptics Intensity Meter + Dedicated Slider
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("MAC HAPTICS METER")
                        .font(.system(size: 8.2, weight: .semibold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(palette.textMuted)

                    if !lastBadge.isEmpty && isOn {
                        Text(lastBadge)
                            .font(.system(size: 7.8, weight: .bold, design: .monospaced))
                            .foregroundStyle(palette.activeInk)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.activeFill))
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }

                    Spacer()

                    Text("\(Int((intensity * 100).rounded()))%")
                        .font(.system(size: 9.8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isOn ? palette.textPrimary : palette.textDim)
                }

                // Segmented 14-bar dedicated Mac Haptics live response meter
                HStack(spacing: 3) {
                    ForEach(0..<14, id: \.self) { idx in
                        let frac = Float(idx + 1) / 14.0
                        let lit = isOn && meterLevel >= (frac - 0.06)
                        let baseCap = isOn && Float(intensity) >= (frac - 0.04)
                        Capsule()
                            .fill(
                                lit
                                    ? palette.activeFill
                                    : (baseCap ? palette.textPrimary.opacity(0.20) : palette.surfaceHi)
                            )
                            .frame(height: lit ? 5.5 : 3.5)
                            .animation(.easeOut(duration: 0.09), value: lit)
                    }
                }
                .frame(height: 6)

                ThemedSlider(
                    value: $intensity,
                    palette: palette,
                    compact: true,
                    onEditingEnded: {
                        if isOn { onPreview() }
                    }
                )
            }
            .opacity(isOn ? 1.0 : 0.42)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isOn ? palette.borderHi.opacity(0.85) : palette.border, lineWidth: 0.9)
        )
    }
}

// MARK: - Section Pill Switcher (Trackpad · Keyboard Lighting)

private struct SectionPillSwitcher: View {
    @Binding var selection: PopoverSection
    let trackpadActive: Bool
    let keyboardActive: Bool
    let palette: ThemePalette

    var body: some View {
        HStack(spacing: 4) {
            ForEach(PopoverSection.allCases) { sec in
                let isSelected = (selection == sec)
                let dotLit = (sec == .trackpad) ? trackpadActive : keyboardActive
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                        selection = sec
                    }
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: sec.systemIcon)
                            .font(.system(size: 9.8, weight: .semibold))
                        Text(sec.title)
                            .font(.system(size: 10.4, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        Circle()
                            .fill(
                                dotLit
                                    ? (isSelected ? palette.activeInk.opacity(0.85) : palette.activeFill)
                                    : palette.textDim.opacity(0.32)
                            )
                            .frame(width: 4.5, height: 4.5)
                    }
                    .foregroundStyle(isSelected ? palette.activeInk : palette.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5.5)
                    .padding(.horizontal, 8)
                    .background(
                        Capsule()
                            .fill(isSelected ? palette.activeFill : Color.clear)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(palette.surface))
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.9))
    }
}

// MARK: - Live Tactile Intensity Meter (Trackpad)

private struct LiveIntensityMeter: View {
    let bars: [Float]
    let level: Float
    let beatFlash: Float
    let dropBloomFlash: Float
    let isVisuallyLive: Bool
    let isDrawMode: Bool
    let statusLabel: String
    let palette: ThemePalette

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                (palette.theme == .accent && isVisuallyLive ? palette.activeFill : palette.textPrimary)
                                    .opacity(isVisuallyLive ? (0.14 + Double(max(beatFlash, dropBloomFlash)) * 0.34) : 0.08),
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
                        let height = max(3.0, min(34.0, CGFloat(raw) * CGFloat(20.0 + centerBias * 16.0) + (isVisuallyLive ? 3.5 : 2.5)))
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
            .frame(height: 44)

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
                    .font(.system(size: 9.0, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isVisuallyLive && level > 0.02 ? palette.textPrimary : palette.textDim)
                    .frame(minWidth: 78, alignment: .trailing)
            }
        }
    }
}

// MARK: - Live Keyboard Glow Visualizer (Keyboard Lighting Section)

private struct LiveKeyboardGlowVisualizer: View {
    let glowLevel: Float
    let dropBloom: Float
    let ceiling: Double
    let isLive: Bool
    let statusLabel: String
    let palette: ThemePalette

    private let rows: [[CGFloat]] = [
        [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1.3],
        [1.25, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1.05],
        [1.55, 1, 1, 1, 4.1, 1, 1, 1.35]
    ]

    var body: some View {
        let normGlow = isLive ? Double(max(0, min(1, glowLevel))) : 0.0
        let glowColor = (palette.theme == .accent) ? palette.activeFill : palette.textPrimary

        VStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                glowColor.opacity(isLive ? (0.14 + normGlow * 0.42 + Double(dropBloom) * 0.16) : 0.08),
                                lineWidth: 1
                            )
                    )

                // Soft under-key ambient bloom aura
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        RadialGradient(
                            colors: [
                                glowColor.opacity(isLive ? (0.06 + normGlow * 0.28) : 0.0),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 135
                        )
                    )
                    .padding(4)

                // Minimalist glowing MacBook keyboard silhouette
                VStack(spacing: 4) {
                    ForEach(0..<rows.count, id: \.self) { rIdx in
                        HStack(spacing: 3.5) {
                            ForEach(0..<rows[rIdx].count, id: \.self) { kIdx in
                                let weight = rows[rIdx][kIdx]
                                let centerDist = abs(Double(kIdx) - Double(rows[rIdx].count - 1) * 0.5) / Double(max(1, rows[rIdx].count))
                                let keyAlpha = isLive
                                    ? max(0.10, min(0.95, 0.12 + normGlow * (0.86 - centerDist * 0.22)))
                                    : 0.10

                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(glowColor.opacity(keyAlpha * 0.35))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .strokeBorder(glowColor.opacity(keyAlpha), lineWidth: 0.85)
                                    )
                                    .frame(width: 15.5 * weight, height: 10)
                            }
                        }
                    }
                }
                .animation(.easeOut(duration: 0.08), value: normGlow)
            }
            .frame(height: 56)

            HStack(spacing: 10) {
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.surfaceHi)
                            .frame(height: 3)

                        Capsule()
                            .fill(palette.activeFill.opacity(isLive ? 0.92 : 0.22))
                            .frame(width: max(0, w * CGFloat(normGlow)), height: 3)
                            .animation(.easeOut(duration: 0.08), value: normGlow)
                    }
                }
                .frame(height: 3)

                Text(statusLabel)
                    .font(.system(size: 9.0, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isLive && normGlow > 0.02 ? palette.textPrimary : palette.textDim)
                    .frame(minWidth: 82, alignment: .trailing)
            }
        }
    }
}

// MARK: - Premium First-Time Setup ONLY Walkthrough

private struct FirstTimeSetupView: View {
    @ObservedObject var controller: VibeController
    let palette: ThemePalette
    @State private var step: Int = 0
    @State private var samplePulse: Bool = false

    private let totalSteps = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            // Top bar: App Icon + Title + Corner "I'll learn it myself" button
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 8) {
                    if let iconImg = Bundle.main.image(forResource: "AppIcon") {
                        Image(nsImage: iconImg)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 0.5) {
                        Text("VibePAD \(kVibePADVersionTag)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("First-time setup")
                            .font(.system(size: 9.4, weight: .regular))
                            .foregroundStyle(palette.textMuted)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        controller.completeFirstTimeSetup(skipped: true)
                    }
                } label: {
                    Text("I'll learn it myself")
                        .font(.system(size: 9.4, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(palette.surface))
                        .overlay(Capsule().strokeBorder(palette.borderHi.opacity(0.8), lineWidth: 0.9))
                }
                .buttonStyle(.plain)
            }

            // Sleek 3-step progress bar
            HStack(spacing: 5) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Capsule()
                        .fill(idx <= step ? palette.activeFill : palette.surfaceHi)
                        .frame(height: 3)
                        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: step)
                }
            }

            // Step Content Card
            VStack(alignment: .leading, spacing: 11) {
                switch step {
                case 0:
                    stepAudioPrivacyCard
                case 1:
                    stepTrackpadEngineCard
                default:
                    stepKeyboardLightCard
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderHi.opacity(0.7), lineWidth: 1)
            )
            .animation(.easeInOut(duration: 0.2), value: step)

            // Navigation Footer
            HStack(spacing: 8) {
                if step > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            step -= 1
                        }
                    } label: {
                        Text("Back")
                            .font(.system(size: 10.6, weight: .medium))
                            .foregroundStyle(palette.textMuted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6.5)
                            .background(Capsule().fill(palette.surface))
                            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("Step 1 of 3")
                        .font(.system(size: 9.4, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                }

                Spacer()

                if step < totalSteps - 1 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            step += 1
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Continue")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9.2, weight: .bold))
                        }
                        .font(.system(size: 10.8, weight: .semibold))
                        .foregroundStyle(palette.activeInk)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6.5)
                        .background(Capsule().fill(palette.activeFill))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.24)) {
                            controller.completeFirstTimeSetup(skipped: false)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text("Start VibePAD")
                            Image(systemName: "sparkles")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .font(.system(size: 10.8, weight: .semibold))
                        .foregroundStyle(palette.activeInk)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 6.5)
                        .background(Capsule().fill(palette.activeFill))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var stepAudioPrivacyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(palette.activeFill.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "waveform.and.magnifyingglass")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Private Local Audio")
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Zero drivers · 100% on-device")
                        .font(.system(size: 9.4, weight: .regular))
                        .foregroundStyle(palette.textDim)
                }
            }

            Text("On first launch, allow System Audio Recording Only when prompted by macOS so VibePAD can analyze playing media locally. No audio is ever recorded or sent anywhere.")
                .font(.system(size: 10.3, weight: .regular))
                .lineSpacing(2.2)
                .foregroundStyle(palette.textPrimary.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button {
                    controller.requestFirstLaunchAudioPermission()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: controller.setupAudioPermissionState == .granted ? "checkmark.circle.fill" : "lock.open.fill")
                            .font(.system(size: 10))
                        Text(controller.setupAudioPermissionState == .granted ? "Audio Ready" : "Allow System Audio")
                    }
                }
                .buttonStyle(ThemedMiniButtonStyle(
                    inverted: controller.setupAudioPermissionState != .granted,
                    palette: palette
                ))

                if controller.setupAudioPermissionState == .needsPermission {
                    Button("Open Settings") {
                        controller.openAudioPrivacySettings()
                    }
                    .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
                }
            }
        }
    }

    private var stepTrackpadEngineCard: some View {
        VStack(alignment: .leading, spacing: 9.5) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(palette.activeFill.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Feel Sound with VibeEngine")
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Force Touch trackpad synthesis")
                        .font(.system(size: 9.4, weight: .regular))
                        .foregroundStyle(palette.textDim)
                }
            }

            VStack(alignment: .leading, spacing: 5.5) {
                featureBullet(icon: "music.note", text: "6 Feel presets including Cinema, Velvet Voice Lyrics & Drop-Bloom")
                featureBullet(icon: "mic.fill", text: "Live Mic reacts to room sound, voice & claps with auto noise calibration")
                featureBullet(icon: "slider.horizontal.3", text: "4-mode silent Draw, App Focus & independent Mac Haptics intensity")
            }

            Button {
                samplePulse = true
                controller.playOnboardingFeelSample()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    samplePulse = false
                }
            } label: {
                HStack(spacing: 5.5) {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Tap to Feel Sample")
                }
            }
            .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
            .scaleEffect(samplePulse ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.12), value: samplePulse)
        }
    }

    private var stepKeyboardLightCard: some View {
        VStack(alignment: .leading, spacing: 9.5) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(palette.activeFill.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "keyboard.fill")
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("See Sound with VibeLightEngine")
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Perceptual MacBook keyboard lighting")
                        .font(.system(size: 9.4, weight: .regular))
                        .foregroundStyle(palette.textDim)
                }
            }

            VStack(alignment: .leading, spacing: 5.5) {
                featureBullet(icon: "sun.max.fill", text: "Music Glow, Beat Pulse, Vocal Glow & zero-audio Calm Breath")
                featureBullet(icon: "bolt.shield.fill", text: "Runs solo or synced with Trackpad off one shared 100 Hz DSP pass")
                featureBullet(icon: "arrow.uturn.backward.circle", text: "Zero-wear hardware fades & exact original brightness restoration")
            }

            if controller.keyboardHardwareWarning == nil {
                Button {
                    controller.playOnboardingGlowPreview()
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Preview Keyboard Glow")
                    }
                }
                .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
            }
        }
    }

    private func featureBullet(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 9.2, weight: .semibold))
                .foregroundStyle(palette.textMuted)
                .frame(width: 13, alignment: .center)
                .padding(.top, 1.5)
            Text(text)
                .font(.system(size: 9.8, weight: .regular))
                .foregroundStyle(palette.textPrimary.opacity(0.84))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Bottom-Right GitHub One-Click Updater Circle

private struct UpdaterCornerControl: View {
    let status: UpdateStatus
    let palette: ThemePalette
    let onCheck: () -> Void
    @State private var spinAngle: Double = 0

    var body: some View {
        HStack(spacing: 5) {
            if let text = status.shortText {
                Text(text)
                    .font(.system(size: 8.3, weight: .medium, design: .monospaced))
                    .foregroundStyle(status == .upToDate ? palette.textPrimary : palette.textMuted)
                    .lineLimit(1)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }

            Button(action: onCheck) {
                ZStack {
                    Circle()
                        .fill(palette.surface)
                        .overlay(
                            Circle()
                                .strokeBorder(status.isBusy ? palette.activeFill : palette.borderHi, lineWidth: 0.9)
                        )
                        .frame(width: 19, height: 19)

                    Image(systemName: status == .upToDate ? "checkmark" : "arrow.clockwise")
                        .font(.system(size: 8.6, weight: .semibold))
                        .foregroundStyle(status.isBusy || status == .upToDate ? palette.textPrimary : palette.textMuted)
                        .rotationEffect(.degrees(status.isBusy ? spinAngle : 0))
                }
            }
            .buttonStyle(.plain)
            .disabled(status.isBusy)
            .help("Check GitHub for VibePAD updates")
            .onChange(of: status.isBusy) { _, busy in
                if busy {
                    spinAngle = 0
                    withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                        spinAngle = 360
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.15)) {
                        spinAngle = 0
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: status)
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
        if case .error(let msg) = controller.captureState {
            return msg
        }
        return nil
    }

    private var isMicPermissionError: Bool {
        captureErrorMessage?.lowercased().contains("microphone") == true
    }

    private var isTrackpadVisuallyLive: Bool {
        if controller.isRingtoneSyncActive { return true }
        if controller.isPausedForCall || controller.isPausedForLowPower { return false }
        if controller.isDrawMode { return true }
        return controller.isEnabled && !controller.isPausedForNoHeadphones && !controller.isWaitingForFocusedApp && !isSleeping
    }

    private var isKeyboardVisuallyLive: Bool {
        guard controller.keyboardHardwareWarning == nil else { return false }
        if !controller.keyboardLightEnabled {
            return controller.keyboardBrightness > 0.01
        }
        if controller.isKeyboardPausedByAutomation { return false }
        if !controller.keyboardLightMode.needsAudioCapture { return true }
        if case .error = controller.captureState { return false }
        return true
    }

    private let topRowPresets: [FeelPreset] = [.bassOnly, .rhythmBass, .cinema]
    private let bottomRowPresets: [FeelPreset] = [.lyrics, .fullSong, .subtle]
    private let topRowLights: [KeyboardLightMode] = [.musicGlow, .beatPulse]
    private let bottomRowLights: [KeyboardLightMode] = [.vocalGlow, .calmBreath]

    var body: some View {
        Group {
            if !controller.hasCompletedFirstTimeSetup {
                FirstTimeSetupView(controller: controller, palette: palette)
            } else {
                mainControlBody
            }
        }
        .padding(14)
        .frame(width: 320)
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

    private var mainControlBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. Header: Brand + Tagline + 3 Theme Circles + Context Power Switch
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

                if controller.activeSection == .trackpad {
                    ThemedToggle(
                        isOn: controller.isDrawMode ? true : controller.isEnabled,
                        palette: palette,
                        onToggle: { controller.toggleEnabled(withFeedback: true) }
                    )
                } else {
                    ThemedToggle(
                        isOn: controller.keyboardLightEnabled,
                        palette: palette,
                        onToggle: { controller.toggleKeyboardLighting() }
                    )
                }
            }

            // 2. Dual-Section Pill Switcher (Trackpad · Keyboard Lighting)
            SectionPillSwitcher(
                selection: $controller.activeSection,
                trackpadActive: controller.isEnabled || controller.isDrawMode,
                keyboardActive: controller.keyboardLightEnabled,
                palette: palette
            )

            // 3. Active Section Content
            if controller.activeSection == .trackpad {
                trackpadSectionView
            } else {
                keyboardLightingSectionView
            }

            // 4. Concise Expandable About Card (Credits os6 & shiwang + VibeEngine & VibeLightEngine story)
            if showAbout {
                VStack(alignment: .leading, spacing: 5) {
                    Text("VibePAD \(kVibePADVersionTag) by SwayPeak")
                        .font(.system(size: 10.0, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Started from nospeaker's MultitouchSupport haptic bridge (by os6 & shiwang) and rebuilt into two independent real-time engines: VibeEngine (100 Hz CoreAudio/vDSP tactile presets, Velvet Voice, Cinema, 4-mode Draw, Live Mic & Mac Haptics) and VibeLightEngine (zero-wear CoreBrightness keyboard lighting). All audio is analyzed locally and never recorded or sent anywhere.")
                        .font(.system(size: 9.4, weight: .regular))
                        .lineSpacing(1.6)
                        .foregroundStyle(palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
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

            // 5. Footer: Launch at Login + Hotkey + About + Quit + Bottom Corner Credits & GitHub Updater Circle
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    ThemedCheckbox(
                        label: "Launch at Login",
                        isChecked: controller.launchAtLogin,
                        palette: palette,
                        action: { controller.setLaunchAtLogin(!controller.launchAtLogin) }
                    )

                    Spacer(minLength: 4)

                    Text("⌥⇧V")
                        .font(.system(size: 9.2, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textMuted)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 0.9)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .help("Global shortcut to toggle VibePAD Trackpad on or off")

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showAbout.toggle()
                        }
                    } label: {
                        Text("About")
                            .font(.system(size: 10.4, weight: showAbout ? .semibold : .medium))
                            .foregroundStyle(showAbout ? palette.textPrimary : palette.textMuted)
                    }
                    .buttonStyle(.plain)

                    Button("Quit", action: onQuit)
                        .font(.system(size: 10.4, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                        .buttonStyle(.plain)
                }

                // Bottom Corner Credits (left) + GitHub Self-Updater Circle (right)
                HStack(alignment: .center, spacing: 6) {
                    Text("\(kVibePADVersionTag) · Created by SwayPeak · Built off nospeaker")
                        .font(.system(size: 8.4, weight: .regular))
                        .foregroundStyle(palette.textDim.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Spacer(minLength: 4)

                    UpdaterCornerControl(
                        status: controller.updateStatus,
                        palette: palette,
                        onCheck: { controller.checkForUpdates() }
                    )
                }
            }
        }
    }

    // MARK: - Trackpad Section (VibeEngine)

    private var trackpadSectionView: some View {
        VStack(alignment: .leading, spacing: 9.5) {
            LiveIntensityMeter(
                bars: controller.spectrumBars,
                level: controller.liveLevel,
                beatFlash: controller.beatFlash,
                dropBloomFlash: controller.dropBloomFlash,
                isVisuallyLive: isTrackpadVisuallyLive,
                isDrawMode: controller.isDrawMode,
                statusLabel: controller.trackpadStatusLabel,
                palette: palette
            )

            if let warning = controller.hardwareWarning ?? ((!controller.isDrawMode && !controller.isPausedByAutomation) ? captureErrorMessage : nil) {
                warningBanner(warning, isAudioErr: captureErrorMessage != nil && controller.hardwareWarning == nil)
            }

            // Main Tactile Intensity Slider
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("INTENSITY")
                        .font(.system(size: 9.0, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text("\(Int((controller.intensity * 100).rounded()))%")
                        .font(.system(size: 10.6, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                }

                ThemedSlider(value: $controller.intensity, palette: palette)
            }
            .opacity((controller.isEnabled || controller.isDrawMode || controller.isRingtoneSyncActive) ? 1.0 : 0.45)

            // 6 Feel Presets (2 x 3 Grid)
            VStack(alignment: .leading, spacing: 5.5) {
                HStack {
                    Text("FEEL")
                        .font(.system(size: 9.0, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(
                        controller.isRingtoneSyncActive
                            ? "Syncing to incoming ringtone"
                            : (controller.isDrawMode ? controller.drawTexture.shortDescription : controller.preset.subtitle)
                    )
                    .font(.system(size: 9.4, weight: .regular))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
                }

                VStack(spacing: 5.5) {
                    HStack(spacing: 5.5) {
                        ForEach(topRowPresets) { item in presetPill(item) }
                    }
                    HStack(spacing: 5.5) {
                        ForEach(bottomRowPresets) { item in presetPill(item) }
                    }
                }
            }
            .opacity(controller.isDrawMode ? 0.42 : 1.0)

            dividerLine

            // Mode, Live Mic, Mac Haptics (with Dedicated Meter) & Disable Toggles
            VStack(alignment: .leading, spacing: 6.5) {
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
                    dimmed: controller.liveMicEnabled,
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
                    title: "Live Mic",
                    subtext: controller.liveMicEnabled && controller.isCalibratingMic
                        ? "(Calibrating room noise floor...)"
                        : "(React to room audio, voice & claps · bypasses Call Auto-Off)",
                    isOn: controller.liveMicEnabled,
                    palette: palette,
                    action: { controller.toggleLiveMic() }
                )

                // Dedicated Mac Haptics card with its OWN independent intensity meter & slider
                MacHapticsDedicatedCard(
                    isOn: storedMacHaptics,
                    intensity: $controller.macHapticsIntensity,
                    meterLevel: controller.macHapticsMeterLevel,
                    lastBadge: controller.macHapticsLastBadge,
                    palette: palette,
                    onToggle: {
                        storedMacHaptics.toggle()
                        if storedMacHaptics {
                            controller.triggerMacHapticsPreview(kind: .spaceSwipe)
                        }
                    },
                    onPreview: {
                        controller.triggerMacHapticsPreview(kind: .sliderPreview)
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
                    title: "4-Finger Tap to Pause/Resume",
                    subtext: (storedFourFingerTap && controller.kbFourFingerTapEnabled)
                        ? "(4-step cycle: 1 Trackpad ON · 2 Keyboard ON · 3 Trackpad OFF · 4 Keyboard OFF)"
                        : "(Tap 4 fingers anywhere on the trackpad to toggle)",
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
        }
    }

    // MARK: - Keyboard Lighting Section (VibeLightEngine)

    private var keyboardLightingSectionView: some View {
        VStack(alignment: .leading, spacing: 10.5) {
            LiveKeyboardGlowVisualizer(
                glowLevel: controller.keyboardLiveLevel,
                dropBloom: controller.keyboardDropBloom,
                ceiling: controller.keyboardBrightness,
                isLive: isKeyboardVisuallyLive,
                statusLabel: controller.keyboardStatusLabel,
                palette: palette
            )

            if let warning = controller.keyboardHardwareWarning ?? ((controller.shouldRunKeyboardAudio) ? captureErrorMessage : nil) {
                warningBanner(warning, isAudioErr: captureErrorMessage != nil && controller.keyboardHardwareWarning == nil)
            }

            // Conjoined Mac Keyboard Brightness Slider (1:1 Synced with macOS Control Center)
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 6) {
                    Text("BRIGHTNESS")
                        .font(.system(size: 9.0, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(palette.textMuted)

                    Text("MAC SYNC")
                        .font(.system(size: 7.6, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(palette.surface))
                        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.8))

                    Spacer()

                    Text("\(Int((controller.keyboardBrightness * 100).rounded()))%")
                        .font(.system(size: 10.6, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                }

                ThemedSlider(value: $controller.keyboardBrightness, palette: palette)
            }
            .opacity(controller.keyboardHardwareWarning == nil ? 1.0 : 0.45)

            // 2 x 2 Lighting Mode Grid
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("LIGHTING")
                        .font(.system(size: 9.0, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text(controller.keyboardLightMode.subtitle)
                        .font(.system(size: 9.3, weight: .regular))
                        .foregroundStyle(palette.textDim)
                        .lineLimit(1)
                }

                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(topRowLights) { mode in lightModePill(mode) }
                    }
                    HStack(spacing: 6) {
                        ForEach(bottomRowLights) { mode in lightModePill(mode) }
                    }
                }
            }
            .opacity(controller.keyboardHardwareWarning == nil ? 1.0 : 0.45)

            dividerLine

            // Keyboard Lighting Controls + Disable Section
            VStack(alignment: .leading, spacing: 8) {
                ModeToggleRow(
                    title: "Keep Soft Base Glow",
                    subtext: "(Keeps keys softly lit between beats during music; off = full dark-to-bright contrast)",
                    isOn: controller.keyboardKeepSoftBase,
                    palette: palette,
                    action: { controller.keyboardKeepSoftBase.toggle() }
                )

                AppFocusRow(
                    isOn: controller.appFocusEnabled,
                    selectedTarget: controller.appFocusTarget,
                    activeAppLabel: controller.appFocusSnapshot.activeAppLabel,
                    dimmed: controller.liveMicEnabled || !controller.keyboardLightMode.needsAudioCapture,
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
                    title: "Live Mic",
                    subtext: "(Sync keyboard lighting & trackpad to room music, voice & claps)",
                    isOn: controller.liveMicEnabled,
                    palette: palette,
                    action: { controller.toggleLiveMic() }
                )

                ModeToggleRow(
                    title: "4-Finger Tap to Pause/Resume",
                    subtext: (controller.fourFingerTapEnabled && controller.kbFourFingerTapEnabled)
                        ? "(4-step cycle: 1 Trackpad ON · 2 Keyboard ON · 3 Trackpad OFF · 4 Keyboard OFF)"
                        : "(Tap 4 fingers anywhere on the trackpad to toggle keyboard lighting)",
                    isOn: controller.kbFourFingerTapEnabled,
                    palette: palette,
                    action: { controller.kbFourFingerTapEnabled.toggle() }
                )

                ModeToggleRow(
                    title: "Automatically switch off when on a call",
                    subtext: "(Pauses lighting & restores original brightness while on a call)",
                    isOn: controller.kbPauseOnCall,
                    palette: palette,
                    action: { controller.kbPauseOnCall.toggle() }
                )

                ModeToggleRow(
                    title: "Automatically switch off in Low Power Mode",
                    subtext: "(Pauses lighting & restores original brightness in Low Power Mode)",
                    isOn: controller.kbPauseInLowPowerMode,
                    palette: palette,
                    action: { controller.kbPauseInLowPowerMode.toggle() }
                )
            }
        }
    }

    // MARK: - Shared Helpers

    private func warningBanner(_ text: String, isAudioErr: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(text)
                .font(.system(size: 9.8, weight: .medium))
                .foregroundStyle(palette.textPrimary.opacity(0.86))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if isAudioErr {
                    Button(isMicPermissionError ? "Open Mic Settings" : "Open Settings") {
                        if isMicPermissionError {
                            controller.openMicrophonePrivacySettings()
                        } else {
                            controller.openAudioPrivacySettings()
                        }
                    }
                    .buttonStyle(ThemedMiniButtonStyle(inverted: true, palette: palette))
                }
                Button("Retry") {
                    controller.retryHardwareAndAudio()
                }
                .buttonStyle(ThemedMiniButtonStyle(inverted: false, palette: palette))
            }
        }
        .padding(9.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderHi, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
                .font(.system(size: 10.4, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .foregroundStyle(selected ? palette.activeInk : palette.textMuted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .padding(.horizontal, 5)
                .background(Capsule().fill(selected ? palette.activeFill : palette.surface))
                .overlay(Capsule().strokeBorder(selected ? palette.activeFill : palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: selected)
    }

    private func lightModePill(_ mode: KeyboardLightMode) -> some View {
        let selected = (controller.keyboardLightMode == mode)
        return Button {
            controller.selectKeyboardLightMode(mode)
        } label: {
            Text(mode.title)
                .font(.system(size: 10.6, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(selected ? palette.activeInk : palette.textMuted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .padding(.horizontal, 6)
                .background(Capsule().fill(selected ? palette.activeFill : palette.surface))
                .overlay(Capsule().strokeBorder(selected ? palette.activeFill : palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: selected)
    }

    @ViewBuilder
    private var statusDot: some View {
        let activeLive = (controller.activeSection == .trackpad)
            ? isTrackpadVisuallyLive
            : (controller.shouldRunKeyboardLighting && isKeyboardVisuallyLive)
        let activePaused = (controller.activeSection == .trackpad)
            ? (controller.isEnabled && (isSleeping || controller.isPausedByAutomation || controller.isWaitingForFocusedApp))
            : (controller.keyboardLightEnabled && (isSleeping || controller.isKeyboardPausedByAutomation))
        let pulseVal = (controller.activeSection == .trackpad) ? controller.beatFlash : controller.keyboardLiveLevel

        ZStack {
            if activeLive {
                Circle()
                    .fill(palette.activeFill.opacity(0.22 + Double(pulseVal) * 0.45))
                    .frame(width: 14, height: 14)
                    .scaleEffect(1.0 + CGFloat(pulseVal) * 0.35)
                    .animation(.easeOut(duration: 0.08), value: pulseVal)

                Circle()
                    .fill(palette.activeFill)
                    .frame(width: 7, height: 7)
            } else if activePaused {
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
            .font(.system(size: 10.0, weight: .semibold))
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

// MARK: - App Delegate, Signal Safety & Menu Bar Host

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: VibeController!
    private var iconAnimator: PeaceIconAnimator!
    private var hotKey: GlobalHotKey?
    private var outsideClickMonitor: Any?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let appIcon = Bundle.main.image(forResource: "AppIcon") {
            NSApp.applicationIconImage = appIcon
        }

        controller = VibeController()
        installEmergencySignalHandlers()

        // 1. Menu Bar Status Item with Animated Peace-Sign Vector Icon
        statusItem = NSStatusBar.system.statusItem(withLength: 26)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "VibePAD \(kVibePADVersionTag) — acoustics you can feel (⌥⇧V)"
        }

        iconAnimator = PeaceIconAnimator(button: statusItem.button)
        iconAnimator.update(
            energy: 0,
            enabled: controller.anyEngineEnabled,
            sleepingOrPaused: controller.isPausedByAutomation && !controller.shouldRunKeyboardLighting
        )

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
        popover.behavior = controller.hasCompletedFirstTimeSetup ? .transient : .applicationDefined
        popover.animates = true
        popover.delegate = self

        controller.onFirstTimeSetupCompleted = { [weak self] in
            guard let self else { return }
            self.popover.behavior = .transient
            if self.popover.isShown {
                self.installOutsideMonitor()
            }
        }

        let initialTheme = AppTheme(rawValue: UserDefaults.standard.string(forKey: "vibepad.theme") ?? "") ?? .blackWhite
        applyPopoverAppearance(for: initialTheme)

        // 3. Global Hotkey: ⌥⇧V (Option + Shift + V)
        hotKey = GlobalHotKey { [weak self] in
            self?.controller.toggleEnabled(withFeedback: true)
        }

        // 4. First-Time Setup ONLY Auto-Open: pops open cleanly ONCE on very first launch!
        if !controller.hasCompletedFirstTimeSetup {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.controller.hasCompletedFirstTimeSetup, let button = self.statusItem.button else { return }
                self.openPopover(anchor: button)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeOutsideMonitor()
        sigTermSource?.cancel()
        sigIntSource?.cancel()
        iconAnimator?.stop()
        controller?.shutdown()
    }

    /// Guarantees clean MTActuatorClose + exact keyboard brightness restoration even on SIGTERM / SIGINT.
    private func installEmergencySignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.iconAnimator?.stop()
            self?.controller?.shutdown()
            exit(0)
        }
        term.resume()
        sigTermSource = term

        signal(SIGINT, SIG_IGN)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.iconAnimator?.stop()
            self?.controller?.shutdown()
            exit(0)
        }
        intr.resume()
        sigIntSource = intr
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

    private func openPopover(anchor: NSStatusBarButton) {
        guard !popover.isShown else { return }
        controller.setPopoverVisible(true)
        popover.behavior = controller.hasCompletedFirstTimeSetup ? .transient : .applicationDefined
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        if controller.hasCompletedFirstTimeSetup {
            installOutsideMonitor()
        }
    }

    private func togglePopover(anchor: NSStatusBarButton) {
        if popover.isShown {
            closePopover()
        } else {
            openPopover(anchor: anchor)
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
            : (controller.isEnabled ? "Turn Off Trackpad  (⌥⇧V)" : "Turn On Trackpad  (⌥⇧V)")
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let kbItem = NSMenuItem(
            title: controller.keyboardLightEnabled ? "Turn Off Keyboard Lighting" : "Turn On Keyboard Lighting",
            action: #selector(menuToggleKeyboardLighting),
            keyEquivalent: ""
        )
        kbItem.target = self
        menu.addItem(kbItem)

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

        let updateItem = NSMenuItem(title: "Check for Updates...", action: #selector(menuCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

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

    @objc private func menuToggleKeyboardLighting() {
        controller.toggleKeyboardLighting()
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

    @objc private func menuCheckForUpdates() {
        if let button = statusItem.button {
            openPopover(anchor: button)
        }
        controller.checkForUpdates()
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
