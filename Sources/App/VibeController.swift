// VibeController.swift
// VibePAD V5 — Unified Dual-Engine, Vibe Link, Vibe Studio & Live Telemetry Controller
//
// Fixes & Upgrades over V4:
//   - VP-1: Single authoritative @MainActor source of truth (zero shadow @AppStorage mirrors in views)
//   - VP-2: syncAnalyzerConfig() unions vocal, cinema & side-FFT across Vibe Haptics, Vibe Light & Vibe Studio
//   - VP-3: isCalibratingMic driven strictly from actual AudioAnalyzer active stream frames
//   - #108: Unified per-app App Focus memory (FeelPreset + KeyboardLightMode + Studio rig ID)
//   - #118: Real CACurrentMediaTime() dt propagation through VibeLink -> both engines
//   - #119: Zero-Task DispatchQueue.main.async telemetry bridge gated by >1% delta
//   - #81/#83/#84/#111/#112: Full Vibe Studio store, Test Beat synthesizer & HOLD A/B baseline compare
//   - #85: Eyes-Free 4-Finger Tap signatures preserving armed Studio rigs across OFF -> ON cycles
//   - #91/#115/#117/#44/#61: Per-event Mac Haptics filter, Knurled Scroller, Rubber Edge Bumper, Thermal Guard, Wake pulse
//   - Live Telemetry Console: 100% real engine/Mach telemetry, Trackpad Health & 1-tap Actuator Self-Test (0.0% idle CPU)

import AppKit
import CoreAudio
import Foundation
import QuartzCore
import ServiceManagement
import SwiftUI

// MARK: - Lock-Protected Cross-Thread Parameter Mirrors (True Swift 6 Sendable Safety)

final class AtomicRuntimeMirrors: @unchecked Sendable {
    struct Snapshot: Sendable {
        var audioHapticsAllowed: Bool = true
        var keyboardAudioAllowed: Bool = false
        var ringtoneActive: Bool = false
        var liveMicActive: Bool = false
        var intensity: Float = 0.72
        var preset: FeelPreset = .bassOnly
        var kbBrightness: Float = 0.80
        var kbBrightnessRevision: UInt64 = 0
        var kbMode: KeyboardLightMode = .musicGlow
        var kbSoftBase: Bool = true
        var activeStudioConfig: StudioPresetConfig? = nil
        var popoverOpen: Bool = false
        var studioTabOpen: Bool = false
        var telemetryTabOpen: Bool = false
    }

    private var lock = os_unfair_lock()
    private var state = Snapshot()
    private var lastUIPushTime: CFTimeInterval = 0
    private var lastMenuBarPushTime: CFTimeInterval = 0
    private var lastMenuBarWasSilent: Bool = true
    private var lastPushedTrackMeter: Float = -1
    private var lastPushedKbMeter: Float = -1
    private var lastFrameWallTime: CFTimeInterval = 0

    func updateParams(
        audioHapticsAllowed: Bool,
        keyboardAudioAllowed: Bool,
        ringtoneActive: Bool,
        liveMicActive: Bool,
        intensity: Float,
        preset: FeelPreset,
        kbBrightness: Float,
        kbBrightnessRevision: UInt64,
        kbMode: KeyboardLightMode,
        kbSoftBase: Bool,
        activeStudioConfig: StudioPresetConfig?
    ) {
        os_unfair_lock_lock(&lock)
        state.audioHapticsAllowed = audioHapticsAllowed
        state.keyboardAudioAllowed = keyboardAudioAllowed
        state.ringtoneActive = ringtoneActive
        state.liveMicActive = liveMicActive
        state.intensity = intensity
        state.preset = preset
        state.kbBrightness = kbBrightness
        state.kbBrightnessRevision = kbBrightnessRevision
        state.kbMode = kbMode
        state.kbSoftBase = kbSoftBase
        state.activeStudioConfig = activeStudioConfig
        os_unfair_lock_unlock(&lock)
    }

    func setPopoverState(open: Bool, studioTab: Bool, telemetryTab: Bool) {
        os_unfair_lock_lock(&lock)
        state.popoverOpen = open
        state.studioTabOpen = open && studioTab
        state.telemetryTabOpen = open && telemetryTab
        os_unfair_lock_unlock(&lock)
    }

    func isTelemetryTabOpen() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return state.telemetryTabOpen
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

    /// Measures real wall-clock `dt` between ticks (#118) safely clamped to `0.002...0.050`.
    func measureFrameDt(now: CFTimeInterval) -> Float {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let dt: Double
        if lastFrameWallTime > 0 {
            dt = now - lastFrameWallTime
        } else {
            dt = 0.010
        }
        lastFrameWallTime = now
        return vibeSafeDt(dt)
    }

    func resetFrameClock() {
        os_unfair_lock_lock(&lock)
        lastFrameWallTime = 0
        os_unfair_lock_unlock(&lock)
    }

    /// #119 Delta-gated throttle for zero-Task main-thread telemetry pushes.
    func shouldPushThrottle(
        now: CFTimeInterval,
        isSilentOrZero: Bool,
        popoverOpen: Bool,
        studioOpen: Bool,
        trackMeter: Float,
        kbMeter: Float
    ) -> (pushUI: Bool, pushMenuBar: Bool) {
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

        if popoverOpen && (now - lastUIPushTime) >= 0.025 {
            let delta = max(abs(trackMeter - lastPushedTrackMeter), abs(kbMeter - lastPushedKbMeter))
            // Always update Studio scope at ~25 Hz when open, or when telemetry moved > 1%
            if studioOpen || delta > 0.01 || (now - lastUIPushTime) >= 0.14 {
                pushUI = true
                lastUIPushTime = now
                lastPushedTrackMeter = trackMeter
                lastPushedKbMeter = kbMeter
            }
        }
        return (pushUI, pushMenuBar)
    }
}

// MARK: - Shared App Controller & Dual-Engine Unified State Machine

@MainActor
final class VibeController: ObservableObject {

    // MARK: Onboarding State
    @Published var hasCompletedFirstTimeSetup: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedFirstTimeSetup, forKey: VibeDefaultsKeys.v5FirstTimeSetupDone)
        }
    }
    @Published var setupAudioPermissionState: AudioPermissionCheckState = .unchecked

    enum AudioPermissionCheckState: Equatable {
        case unchecked
        case granted
        case needsPermission
    }

    // MARK: Active Popover Section (4 Tabs)
    @Published var activeSection: PopoverSection {
        didSet {
            guard activeSection != oldValue else { return }
            UserDefaults.standard.set(activeSection.rawValue, forKey: VibeDefaultsKeys.section)
            if activeSection != .vibeStudio && isTestBeatRunning {
                stopStudioTestBeat()
            }
            mirrors.setPopoverState(
                open: popoverVisible,
                studioTab: activeSection == .vibeStudio,
                telemetryTab: activeSection == .telemetry
            )
            syncTelemetrySampling()
        }
    }

    // MARK: Trackpad (Vibe Haptics) Persisted Preferences
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: VibeDefaultsKeys.enabled)
            if isEnabled { vibeEngine.triggerVelvetFadeIn() }
            reconcileEngineState()
        }
    }

    @Published var intensity: Double {
        didSet {
            UserDefaults.standard.set(intensity, forKey: VibeDefaultsKeys.intensity)
            updateEngineParams()
        }
    }

    @Published var preset: FeelPreset {
        didSet {
            UserDefaults.standard.set(preset.rawValue, forKey: VibeDefaultsKeys.preset)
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
            UserDefaults.standard.set(drawTexture.rawValue, forKey: VibeDefaultsKeys.drawTexture)
            vibeEngine.setDrawTexture(drawTexture)
        }
    }

    @Published var appFocusEnabled: Bool {
        didSet {
            guard appFocusEnabled != oldValue else { return }
            UserDefaults.standard.set(appFocusEnabled, forKey: VibeDefaultsKeys.appFocusEnabled)
            if appFocusEnabled {
                recallPerAppBundle(for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
            } else {
                appFocusSnapshot = .empty
            }
            reconcileEngineState()
        }
    }

    @Published var appFocusTarget: AppFocusTarget {
        didSet {
            guard appFocusTarget != oldValue else { return }
            UserDefaults.standard.set(appFocusTarget.rawValue, forKey: VibeDefaultsKeys.appFocusTarget)
            if appFocusEnabled {
                recallPerAppBundle(for: appFocusTarget, activeLabel: nil)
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

    @Published var liveMicFilterMode: LiveMicFilterMode {
        didSet {
            guard liveMicFilterMode != oldValue else { return }
            UserDefaults.standard.set(liveMicFilterMode.rawValue, forKey: VibeDefaultsKeys.liveMicFilter)
            syncAnalyzerConfig()
        }
    }

    @Published var ringtoneSyncEnabled: Bool {
        didSet {
            guard ringtoneSyncEnabled != oldValue else { return }
            UserDefaults.standard.set(ringtoneSyncEnabled, forKey: VibeDefaultsKeys.ringtoneSync)
            syncRingtoneMonitor()
            reconcileEngineState()
        }
    }

    @Published var headphonesOnly: Bool {
        didSet {
            guard headphonesOnly != oldValue else { return }
            UserDefaults.standard.set(headphonesOnly, forKey: VibeDefaultsKeys.headphonesOnly)
            syncOutputRouteMonitor()
            reconcileEngineState()
        }
    }

    @Published var macHapticsEnabled: Bool {
        didSet {
            guard macHapticsEnabled != oldValue else { return }
            UserDefaults.standard.set(macHapticsEnabled, forKey: VibeDefaultsKeys.macHaptics)
            syncMacHapticsMonitor()
        }
    }

    @Published var macHapticsIntensity: Double {
        didSet {
            UserDefaults.standard.set(macHapticsIntensity, forKey: VibeDefaultsKeys.macHapticsIntensity)
            vibeEngine.setScrollerIntensity(Float(macHapticsIntensity))
        }
    }

    @Published var enabledMacHapticCategories: Set<MacHapticCategory> {
        didSet {
            guard enabledMacHapticCategories != oldValue else { return }
            let rawList = enabledMacHapticCategories.map(\.rawValue).sorted()
            UserDefaults.standard.set(rawList, forKey: VibeDefaultsKeys.macHapticsEnabledCategories)
            macHapticsMonitor.setEnabledCategories(enabledMacHapticCategories)
            syncScrollerAndEdgeMonitors()
        }
    }

    @Published var fourFingerTapEnabled: Bool {
        didSet {
            guard fourFingerTapEnabled != oldValue else { return }
            UserDefaults.standard.set(fourFingerTapEnabled, forKey: VibeDefaultsKeys.fourFingerTap)
            syncFourFingerTapListener()
        }
    }

    @Published var pauseOnCall: Bool {
        didSet {
            guard pauseOnCall != oldValue else { return }
            UserDefaults.standard.set(pauseOnCall, forKey: VibeDefaultsKeys.pauseOnCall)
            syncCallMonitor()
            reconcileEngineState()
        }
    }

    @Published var pauseInLowPowerMode: Bool {
        didSet {
            guard pauseInLowPowerMode != oldValue else { return }
            UserDefaults.standard.set(pauseInLowPowerMode, forKey: VibeDefaultsKeys.pauseInLowPowerMode)
            reconcileEngineState()
        }
    }

    // MARK: Keyboard Lighting (Vibe Light) Persisted Preferences
    @Published var keyboardLightEnabled: Bool {
        didSet {
            guard keyboardLightEnabled != oldValue else { return }
            UserDefaults.standard.set(keyboardLightEnabled, forKey: VibeDefaultsKeys.kbEnabled)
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
                kbBrightnessRevision &+= 1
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
    private var kbBrightnessRevision: UInt64 = 0

    @Published var keyboardLightMode: KeyboardLightMode {
        didSet {
            guard keyboardLightMode != oldValue else { return }
            UserDefaults.standard.set(keyboardLightMode.rawValue, forKey: VibeDefaultsKeys.kbMode)
            syncAnalyzerConfig()
            reconcileEngineState()
        }
    }

    @Published var keyboardKeepSoftBase: Bool {
        didSet {
            guard keyboardKeepSoftBase != oldValue else { return }
            UserDefaults.standard.set(keyboardKeepSoftBase, forKey: VibeDefaultsKeys.kbSoftBase)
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
            UserDefaults.standard.set(kbPauseOnCall, forKey: VibeDefaultsKeys.kbPauseOnCall)
            syncCallMonitor()
            reconcileEngineState()
        }
    }

    @Published var kbFourFingerTapEnabled: Bool {
        didSet {
            guard kbFourFingerTapEnabled != oldValue else { return }
            UserDefaults.standard.set(kbFourFingerTapEnabled, forKey: VibeDefaultsKeys.kbFourFingerTap)
            syncFourFingerTapListener()
        }
    }

    @Published var kbPauseInLowPowerMode: Bool {
        didSet {
            guard kbPauseInLowPowerMode != oldValue else { return }
            UserDefaults.standard.set(kbPauseInLowPowerMode, forKey: VibeDefaultsKeys.kbPauseInLowPowerMode)
            reconcileEngineState()
        }
    }

    @Published var launchAtLogin: Bool = false

    // MARK: Vibe Studio Published State (#81, #83, #84, #111, #112)
    @Published var savedStudioRigs: [StudioPresetConfig] = []
    @Published var activeStudioRigID: UUID? = nil
    @Published var editingStudioRig: StudioPresetConfig = StudioPresetConfig.starterRigs[0]
    @Published var isComparingBaseline: Bool = false
    @Published var isTestBeatRunning: Bool = false
    @Published var studioScope: StudioScopeSnapshot = .idle
    @Published var studioStatusMessage: String? = nil

    // MARK: Live Telemetry & Trackpad Health Published State (0.0% Idle CPU When Closed)
    @Published var telemetrySnapshot: VibeTelemetrySnapshot = .idle
    @Published var actuatorSelfTestStage: ActuatorSelfTestStage = .idle
    @Published var telemetryCopiedFeedback: Bool = false

    // MARK: Bluetooth / Vibe Link Sync Published State
    @Published var isBluetoothOutput: Bool = false
    @Published var bluetoothOffsetMs: Int = 0
    @Published var activeBluetoothDelayMs: Int = 0

    // MARK: Live Runtime State
    @Published var captureState: CaptureState = .stopped
    @Published var isOnCall: Bool = false
    @Published var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var isHeadphonesConnected: Bool = true
    @Published var isSystemAsleep: Bool = false
    @Published var isScreenAsleep: Bool = false
    @Published var isThermalCritical: Bool = false
    @Published var ringingProcessID: AudioObjectID? = nil
    @Published var appFocusSnapshot: AppFocusSnapshot = .empty
    @Published var isCalibratingMic: Bool = false

    // Trackpad live telemetry
    @Published var liveLevel: Float = 0
    @Published var liveHz: Double = 0
    @Published var liveBPM: Double = 0
    @Published var liveBeatConfidence: Float = 0
    @Published var isDucked: Bool = false
    @Published var activeDrawFingers: Int = 0
    @Published var activeDrawPadIndex: Int = -1
    @Published var drawRippleEnergy: Float = 0
    @Published var drawRipplePhase: Float = 0
    @Published var spectrumBars: [Float] = Array(repeating: 0, count: 21)
    @Published var beatFlash: Float = 0
    @Published var dropBloomFlash: Float = 0
    @Published var clapFlash: Float = 0
    @Published var hardwareWarning: String?

    // Mac Haptics meter telemetry
    @Published var macHapticsMeterLevel: Float = 0
    @Published var macHapticsLastBadge: String = ""
    private var macHapticsDecayTask: Task<Void, Never>?

    // Keyboard Lighting live telemetry
    @Published var keyboardLiveLevel: Float = 0
    @Published var keyboardDropBloom: Float = 0
    @Published var keyboardHardwareWarning: String?

    // Updater state
    @Published var updateStatus: UpdateStatus = .idle
    private var updateResetTask: Task<Void, Never>?

    // AppDelegate hooks
    var onMenuBarPulse: ((_ energy: Float, _ riserTension: Float, _ dropBloom: Float, _ enabled: Bool, _ sleepingOrPaused: Bool) -> Void)?
    var onFirstTimeSetupCompleted: (() -> Void)?
    var onRequestDismissPopover: (() -> Void)?
    var onRequestOpenPopoverToSection: ((PopoverSection) -> Void)?

    // Core Engines, Coordinator & Monitors
    private let vibeLink = VibeLinkCoordinator()
    private let vibeEngine = VibeEngine()
    private let vibeLightEngine = VibeLightEngine()
    private let audioAnalyzer = AudioAnalyzer()
    private let studioStore = VibeStudioStore()
    private let updater = VibeUpdater()
    private let callMonitor = CallActivityMonitor()
    private let outputRouteMonitor = OutputRouteMonitor()
    private let ringtoneMonitor = RingtoneMonitor()
    private let appFocusMonitor = AppFocusMonitor()
    private let macHapticsMonitor: MacHapticsMonitor
    private let thermalMonitor = ThermalMonitor()
    private let telemetryEventRing = TelemetryEventRing()
    private let footprintSampler = VibeSystemFootprintSampler()
    private var telemetryTimer: DispatchSourceTimer?
    private var telemetryCopyResetTask: Task<Void, Never>?

    /// True strictly while the popover is open on the Telemetry tab (0.0% idle CPU otherwise).
    var isTelemetryTimerActive: Bool { telemetryTimer != nil }

    private var powerObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenSleepObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?

    private let mirrors = AtomicRuntimeMirrors()
    private var popoverVisible: Bool = false
    private var activeTapMode: ActiveTapMode = .none
    private var appFocusMonitorRunning: Bool = false
    private var drawRunning: Bool = false
    private var calmBreathRunning: Bool = false

    // #111 Zero-audio Studio Test Beat runner (nonisolated GCD queue, zero Swift 6 @MainActor trap)
    private lazy var testBeatRunner: StudioTestBeatRunner = StudioTestBeatRunner(initialParams: currentTestBeatParams())
    private var studioPersistTask: Task<Void, Never>?
    private var studioStatusTask: Task<Void, Never>?

    private enum ActiveTapMode: Equatable {
        case none
        case musicGlobal
        case liveMic
        case appFocus([AudioObjectID])
        case ringtone(AudioObjectID)
    }

    // MARK: Computed States

    var activeStudioRig: StudioPresetConfig? {
        studioStore.effectiveActiveConfig
    }

    var armedStudioRigName: String? {
        studioStore.armedConfigIgnoringAB?.name
    }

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
        !isTestBeatRunning && !isRingtoneSyncActive && isEnabled && !isDrawMode && !isPausedByAutomation
    }

    var shouldRunDrawMode: Bool {
        !isTestBeatRunning && !isRingtoneSyncActive && isDrawMode && !isPausedForCall && !isPausedForLowPower && !isSystemAsleep
    }

    var shouldRunKeyboardLighting: Bool {
        !isTestBeatRunning && keyboardLightEnabled && vibeLightEngine.isAvailable && !isKeyboardPausedByAutomation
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

    // MARK: Init

    init() {
        let defaults = UserDefaults.standard
        VibeDefaultsKeys.migrateV4ToV5IfNeeded(defaults: defaults)

        let savedSetupDone    = defaults.bool(forKey: VibeDefaultsKeys.v5FirstTimeSetupDone)
        let savedSection      = PopoverSection.fromStored(defaults.string(forKey: VibeDefaultsKeys.section))
        let savedEnabled      = defaults.object(forKey: VibeDefaultsKeys.enabled) as? Bool ?? true
        let savedIntensity    = defaults.object(forKey: VibeDefaultsKeys.intensity) as? Double ?? 0.72
        let savedPreset       = FeelPreset.fromStored(defaults.string(forKey: VibeDefaultsKeys.preset))
        let savedTexture      = DrawTexture.fromStored(defaults.string(forKey: VibeDefaultsKeys.drawTexture))
        let savedAppFocusOn   = defaults.object(forKey: VibeDefaultsKeys.appFocusEnabled) as? Bool ?? false
        let savedAppFocusTgt  = AppFocusTarget.fromStored(defaults.string(forKey: VibeDefaultsKeys.appFocusTarget))
        let savedMicFilter    = LiveMicFilterMode.fromStored(defaults.string(forKey: VibeDefaultsKeys.liveMicFilter))
        let savedHeadphones   = defaults.object(forKey: VibeDefaultsKeys.headphonesOnly) as? Bool ?? false
        let savedMacHaptics   = defaults.object(forKey: VibeDefaultsKeys.macHaptics) as? Bool ?? false
        let savedMacHapInt    = defaults.object(forKey: VibeDefaultsKeys.macHapticsIntensity) as? Double ?? 0.78
        let savedFourFinger   = defaults.object(forKey: VibeDefaultsKeys.fourFingerTap) as? Bool ?? false
        let savedCallPause    = defaults.object(forKey: VibeDefaultsKeys.pauseOnCall) as? Bool ?? true
        let savedPowerPause   = defaults.object(forKey: VibeDefaultsKeys.pauseInLowPowerMode) as? Bool ?? true

        let savedCategories: Set<MacHapticCategory>
        if let rawCats = defaults.array(forKey: VibeDefaultsKeys.macHapticsEnabledCategories) as? [String] {
            savedCategories = Set(rawCats.compactMap { MacHapticCategory(rawValue: $0) })
        } else {
            savedCategories = Set(MacHapticCategory.allCases)
        }
        self.macHapticsMonitor = MacHapticsMonitor(enabledCategories: savedCategories)

        let savedKbEnabled    = defaults.object(forKey: VibeDefaultsKeys.kbEnabled) as? Bool ?? false
        let liveMacKbBright   = vibeLightEngine.isAvailable ? Double(vibeLightEngine.conjoinedBrightness) : 0.80
        let savedKbMode       = KeyboardLightMode.fromStored(defaults.string(forKey: VibeDefaultsKeys.kbMode))
        let savedKbSoftBase   = defaults.object(forKey: VibeDefaultsKeys.kbSoftBase) as? Bool ?? true
        let savedKbFourFinger = defaults.object(forKey: VibeDefaultsKeys.kbFourFingerTap) as? Bool ?? false
        let savedKbCallPause  = defaults.object(forKey: VibeDefaultsKeys.kbPauseOnCall) as? Bool ?? true
        let savedKbPowerPause = defaults.object(forKey: VibeDefaultsKeys.kbPauseInLowPowerMode) as? Bool ?? true

        self.hasCompletedFirstTimeSetup = savedSetupDone
        self.activeSection = savedSection
        self.isEnabled = savedEnabled
        self.intensity = max(0.0, min(1.0, savedIntensity))
        self.preset = savedPreset
        self.drawTexture = savedTexture
        self.appFocusEnabled = savedAppFocusOn
        self.appFocusTarget = savedAppFocusTgt
        self.liveMicFilterMode = savedMicFilter
        self.ringtoneSyncEnabled = true
        self.headphonesOnly = savedHeadphones
        self.macHapticsEnabled = savedMacHaptics
        self.macHapticsIntensity = max(0.0, min(1.0, savedMacHapInt))
        self.enabledMacHapticCategories = savedCategories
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

        self.savedStudioRigs = studioStore.savedConfigs
        self.activeStudioRigID = studioStore.activeConfigID
        if let active = studioStore.armedConfigIgnoringAB {
            self.editingStudioRig = active
        } else if let first = studioStore.savedConfigs.first {
            self.editingStudioRig = first
        }

        self.isBluetoothOutput = vibeLink.isBluetoothOutput
        self.bluetoothOffsetMs = vibeLink.currentUserOffsetMs
        self.activeBluetoothDelayMs = vibeLink.activeDelayMs(bypass: false)

        self.hardwareWarning = vibeEngine.statusMessage
        self.keyboardHardwareWarning = vibeLightEngine.statusMessage
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        // Wire Vibe Link Coordinator across all engines
        audioAnalyzer.vibeLink = vibeLink
        vibeEngine.vibeLink = vibeLink
        let lightEngRef = vibeLightEngine
        let mirrorsForFlash = mirrors
        let eventRingForFlash = telemetryEventRing
        vibeLink.setInteractiveLightPulseHandler { pulseInt, decayMs in
            lightEngRef.triggerInteractivePulse(intensity: pulseInt, decayMs: decayMs)
            if mirrorsForFlash.isTelemetryTabOpen() {
                eventRingForFlash.record(
                    engine: "LINK",
                    kind: "FLASH",
                    detail: String(format: "%d%% · %dms", Int((pulseInt * 100).rounded()), decayMs),
                    latencyMs: lightEngRef.telemetryDiagnostics().lastXPCWriteMs
                )
            }
        }
        let analyzerRef = audioAnalyzer
        vibeLink.setTrackTransitionHandler { isCrossfade in
            analyzerRef.notifyTrackTransition(isCrossfade: isCrossfade)
        }

        vibeEngine.setVelvetFadeInEnabled(true)
        vibeEngine.setDrawTexture(savedTexture)
        vibeEngine.setScrollerIntensity(Float(savedMacHapInt))

        syncAnalyzerConfig()
        wirePipeline()
        installSystemObservers()
        syncCallMonitor()
        syncOutputRouteMonitor()
        syncRingtoneMonitor()
        syncMacHapticsMonitor()
        syncFourFingerTapListener()
        thermalMonitor.start()

        if savedSetupDone {
            reconcileEngineState()
        }
    }

    // MARK: Popover Visibility & Cleanup

    func setPopoverVisible(_ visible: Bool) {
        popoverVisible = visible
        mirrors.setPopoverState(
            open: visible,
            studioTab: activeSection == .vibeStudio,
            telemetryTab: activeSection == .telemetry
        )
        audioAnalyzer.setSpectrumEnabled(visible)
        vibeEngine.setDrawSpectrumEnabled(visible)

        if visible {
            refreshBluetoothSyncStatus()
            if let synced = vibeLightEngine.syncFromHardwareIfIdle() {
                applyExternalKeyboardBrightness(synced)
            }
        } else {
            if isTestBeatRunning { stopStudioTestBeat() }
            if isComparingBaseline { setComparingBaseline(false) }
            flushStudioPersistenceIfNeeded()
            beatFlash = 0
            dropBloomFlash = 0
            clapFlash = 0
        }
        syncTelemetrySampling()
    }

    private func applyExternalKeyboardBrightness(_ hwValue: Float) {
        let clamped = Double(max(0.0, min(1.0, hwValue)))
        applyingExternalKeyboardBrightness = true
        keyboardBrightness = clamped
        applyingExternalKeyboardBrightness = false
    }

    func shutdown() {
        stopStudioTestBeat()
        stopTelemetrySampling()
        telemetryCopyResetTask?.cancel()
        flushStudioPersistenceIfNeeded()
        studioStatusTask?.cancel()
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

        thermalMonitor.stop()
        macHapticsMonitor.stop()
        appFocusMonitor.stop()
        ringtoneMonitor.stop()
        callMonitor.stop()
        outputRouteMonitor.stop()
        audioAnalyzer.stop()
        vibeLightEngine.releaseAndRestore(animated: false)
        vibeEngine.closeMotor()
    }

    // MARK: - First-Time Setup Actions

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

    // MARK: - Bluetooth / Vibe Link Offset Controls

    func refreshBluetoothSyncStatus() {
        vibeLink.refreshOutputRoute()
        isBluetoothOutput = vibeLink.isBluetoothOutput
        bluetoothOffsetMs = vibeLink.currentUserOffsetMs
        activeBluetoothDelayMs = vibeLink.activeDelayMs(bypass: liveMicEnabled || isRingtoneSyncActive)
    }

    func setBluetoothOffsetMs(_ offsetMs: Int) {
        vibeLink.setBluetoothOffsetMs(offsetMs)
        bluetoothOffsetMs = vibeLink.currentUserOffsetMs
        activeBluetoothDelayMs = vibeLink.activeDelayMs(bypass: liveMicEnabled || isRingtoneSyncActive)
    }

    // MARK: - User Actions (Vibe Haptics, Vibe Light, Mac Haptics, Slider Detents #48)

    func triggerSliderDetent(atEndStop: Bool) {
        guard !isPausedForCall && !isPausedForLowPower && !isSystemAsleep && !isRingtoneSyncActive else { return }
        let level = macHapticsEnabled ? Float(macHapticsIntensity) : Float(max(0.45, intensity))
        vibeEngine.playMacHaptic(.sliderDetent(atEndStop: atEndStop), intensity: level)
    }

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

    func toggleHeaderMasterForCurrentSection() {
        switch activeSection {
        case .vibeHaptics:
            toggleEnabled(withFeedback: true)
        case .vibeLight:
            toggleKeyboardLighting()
        case .vibeStudio:
            if activeStudioRigID != nil {
                disarmStudioRig()
            } else {
                activateStudioRig(editingStudioRig)
            }
        case .telemetry:
            // Telemetry is a passive live diagnostic console with no on/off switch
            break
        }
    }

    var isHeaderMasterOnForCurrentSection: Bool {
        switch activeSection {
        case .vibeHaptics: return isEnabled || isDrawMode
        case .vibeLight:   return keyboardLightEnabled
        case .vibeStudio:  return activeStudioRigID != nil
        case .telemetry:   return false
        }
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
            keyboardBrightness = 0.85
        }
        keyboardLightEnabled = turningOn
    }

    func selectPreset(_ newPreset: FeelPreset) {
        // Clicking any built-in pill cleanly disarms Studio override for effortless switching
        if activeStudioRigID != nil {
            studioStore.setActiveConfig(id: nil)
            activeStudioRigID = nil
        }
        preset = newPreset
        if appFocusEnabled {
            savePerAppBundle(for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
        }
        if !isDrawMode && !isPausedByAutomation && !isRingtoneSyncActive {
            vibeEngine.playMicroConfirmation(preset: newPreset, intensity: Float(intensity))
        }
    }

    func selectKeyboardLightMode(_ mode: KeyboardLightMode) {
        if activeStudioRigID != nil {
            studioStore.setActiveConfig(id: nil)
            activeStudioRigID = nil
        }
        keyboardLightMode = mode
        if appFocusEnabled {
            savePerAppBundle(for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
        }
    }

    func toggleLiveMic() {
        liveMicEnabled.toggle()
        vibeEngine.playAppFocusConfirmation(enabled: liveMicEnabled, intensity: Float(intensity))
    }

    func selectLiveMicFilter(_ mode: LiveMicFilterMode) {
        liveMicFilterMode = mode
        if !isPausedForCall && !isPausedForLowPower {
            vibeEngine.playAppFocusConfirmation(enabled: true, intensity: Float(intensity))
        }
    }

    func toggleMacHaptics() {
        macHapticsEnabled.toggle()
        if macHapticsEnabled {
            triggerMacHapticsPreview(kind: .spaceSwipe)
        }
    }

    func toggleMacHapticCategory(_ category: MacHapticCategory) {
        if enabledMacHapticCategories.contains(category) {
            enabledMacHapticCategories.remove(category)
        } else {
            enabledMacHapticCategories.insert(category)
        }
    }

    func setMacHapticCategoryPreset(allOn: Bool) {
        enabledMacHapticCategories = allOn ? Set(MacHapticCategory.allCases) : MacHapticCategory.minimalSet
    }

    /// #85 Eyes-Free 4-Finger Tap Signatures (preserves armed Vibe Studio rig across OFF -> ON cycles!).
    func handleFourFingerTapToggle() {
        guard !isRingtoneSyncActive else { return }

        if fourFingerTapEnabled && kbFourFingerTapEnabled {
            let trackpadOn = isEnabled || isDrawMode
            let keyboardOn = keyboardLightEnabled
            switch (trackpadOn, keyboardOn) {
            case (false, false):
                isEnabled = true
                if !isPausedForCall && !isPausedForLowPower {
                    vibeEngine.playFourFingerConfirmation(step: 1, turningOn: true, intensity: Float(intensity))
                }
            case (true, false):
                setKeyboardLightingEnabled(true)
                if !isPausedForCall && !isPausedForLowPower {
                    vibeEngine.playFourFingerConfirmation(step: 2, turningOn: true, intensity: Float(intensity))
                }
            case (true, true):
                if isDrawMode { isDrawMode = false } else { isEnabled = false }
                if !isPausedForCall && !isPausedForLowPower {
                    vibeEngine.playFourFingerConfirmation(step: 3, turningOn: false, intensity: Float(intensity))
                }
            case (false, true):
                setKeyboardLightingEnabled(false)
                if !isPausedForCall && !isPausedForLowPower {
                    vibeEngine.playFourFingerConfirmation(step: 4, turningOn: false, intensity: Float(intensity))
                }
            }
        } else if fourFingerTapEnabled {
            guard !isDrawMode else { return }
            isEnabled.toggle()
            if !isPausedForCall && !isPausedForLowPower {
                vibeEngine.playFourFingerConfirmation(step: isEnabled ? 1 : 3, turningOn: isEnabled, intensity: Float(intensity))
            }
        } else if kbFourFingerTapEnabled {
            toggleKeyboardLighting()
            if !isPausedForCall && !isPausedForLowPower {
                vibeEngine.playFourFingerConfirmation(step: keyboardLightEnabled ? 2 : 4, turningOn: keyboardLightEnabled, intensity: Float(intensity))
            }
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

    // MARK: - Vibe Studio Actions (#81, #83, #84, #111, #112)

    func selectStudioRigForEditing(_ config: StudioPresetConfig, activate: Bool = true) {
        flushStudioPersistenceIfNeeded()
        editingStudioRig = config
        if activate {
            activateStudioRig(config)
        } else {
            syncTestBeatParamsIfRunning()
        }
    }

    func activateStudioRig(_ config: StudioPresetConfig) {
        studioPersistTask?.cancel()
        studioPersistTask = nil
        let saved = studioStore.upsert(config, activate: true, persist: true)
        savedStudioRigs = studioStore.savedConfigs
        activeStudioRigID = saved.id
        editingStudioRig = saved
        if appFocusEnabled {
            savePerAppBundle(for: appFocusTarget, activeLabel: appFocusSnapshot.activeAppLabel)
        }
        syncAnalyzerConfig()
        updateEngineParams()
        syncTestBeatParamsIfRunning()
        vibeEngine.playAppFocusConfirmation(enabled: true, intensity: Float(intensity))
    }

    func disarmStudioRig() {
        flushStudioPersistenceIfNeeded()
        studioStore.setActiveConfig(id: nil)
        activeStudioRigID = nil
        syncAnalyzerConfig()
        updateEngineParams()
        syncTestBeatParamsIfRunning()
        vibeEngine.playAppFocusConfirmation(enabled: false, intensity: Float(intensity))
    }

    func updateEditingStudioRig(_ mutated: StudioPresetConfig) {
        // Live 120 Hz zero-stutter drag update: keep UserDefaults JSON encoding debounced off the drag hot path!
        let saved = studioStore.upsert(mutated, activate: activeStudioRigID == mutated.id, persist: false)
        editingStudioRig = saved
        if activeStudioRigID == saved.id {
            updateEngineParams()
        }
        syncTestBeatParamsIfRunning()
        studioPersistTask?.cancel()
        studioPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.studioStore.flushPersistence()
            self.savedStudioRigs = self.studioStore.savedConfigs
            self.studioPersistTask = nil
        }
    }

    private func flushStudioPersistenceIfNeeded() {
        guard studioPersistTask != nil else { return }
        studioPersistTask?.cancel()
        studioPersistTask = nil
        studioStore.flushPersistence()
        savedStudioRigs = studioStore.savedConfigs
    }

    func cloneBuiltInToStudio(_ preset: FeelPreset) {
        flushStudioPersistenceIfNeeded()
        let cloned = studioStore.cloneFromBuiltIn(preset, activate: true)
        savedStudioRigs = studioStore.savedConfigs
        activeStudioRigID = cloned.id
        editingStudioRig = cloned
        syncAnalyzerConfig()
        updateEngineParams()
        syncTestBeatParamsIfRunning()
        flashStudioStatus("Cloned \(preset.title)")
    }

    func duplicateEditingStudioRig() {
        flushStudioPersistenceIfNeeded()
        if let copy = studioStore.duplicate(id: editingStudioRig.id, activate: true) {
            savedStudioRigs = studioStore.savedConfigs
            activeStudioRigID = copy.id
            editingStudioRig = copy
            updateEngineParams()
            syncTestBeatParamsIfRunning()
            flashStudioStatus("Duplicated rig")
        }
    }

    func deleteEditingStudioRig() {
        flushStudioPersistenceIfNeeded()
        studioStore.delete(id: editingStudioRig.id)
        savedStudioRigs = studioStore.savedConfigs
        activeStudioRigID = studioStore.activeConfigID
        if let first = savedStudioRigs.first {
            editingStudioRig = first
        }
        syncAnalyzerConfig()
        updateEngineParams()
        syncTestBeatParamsIfRunning()
        flashStudioStatus("Deleted rig")
    }

    func setComparingBaseline(_ comparing: Bool) {
        guard comparing != isComparingBaseline else { return }
        isComparingBaseline = comparing
        studioStore.setComparingBaseline(comparing)
        studioScope.isComparingBaseline = comparing
        updateEngineParams()
        syncTestBeatParamsIfRunning()
    }

    func copyStudioRigToClipboard() {
        flushStudioPersistenceIfNeeded()
        if VibeStudioStore.copyToClipboard(editingStudioRig) {
            flashStudioStatus("Copied .vibepad JSON")
            vibeEngine.playQuickSkipTick()
        } else {
            flashStudioStatus("Copy failed")
        }
    }

    func importStudioRigFromClipboard() {
        flushStudioPersistenceIfNeeded()
        do {
            let imported = try studioStore.importFromClipboard(activate: true)
            savedStudioRigs = studioStore.savedConfigs
            activeStudioRigID = imported.id
            editingStudioRig = imported
            syncAnalyzerConfig()
            updateEngineParams()
            syncTestBeatParamsIfRunning()
            flashStudioStatus("Imported \"\(imported.name)\"")
            vibeEngine.playAppFocusConfirmation(enabled: true, intensity: Float(intensity))
        } catch {
            flashStudioStatus("Invalid .vibepad clipboard")
        }
    }

    func importStudioRigFromFileURL(_ url: URL, openStudioTab: Bool = false) {
        flushStudioPersistenceIfNeeded()
        do {
            let imported = try studioStore.importConfig(fromFileURL: url, activate: true)
            savedStudioRigs = studioStore.savedConfigs
            activeStudioRigID = imported.id
            editingStudioRig = imported
            syncAnalyzerConfig()
            updateEngineParams()
            syncTestBeatParamsIfRunning()
            flashStudioStatus("Loaded \"\(imported.name)\"")
            vibeEngine.playAppFocusConfirmation(enabled: true, intensity: Float(intensity))
            if openStudioTab {
                activeSection = .vibeStudio
                onRequestOpenPopoverToSection?(.vibeStudio)
            }
        } catch {
            flashStudioStatus("Could not import .vibepad")
        }
    }

    func exportEditingStudioRigWithPanel() {
        flushStudioPersistenceIfNeeded()
        let configToExport = editingStudioRig
        let panel = NSSavePanel()
        panel.title = "Export VibePAD Studio Rig"
        let cleanFile = configToExport.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(cleanFile).vibepad"
        panel.canCreateDirectories = true
        panel.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task { @MainActor in
                do {
                    try VibeStudioCodec.exportToFile(configToExport, url: url)
                    self.flashStudioStatus("Exported .vibepad")
                } catch {
                    self.flashStudioStatus("Export failed")
                }
            }
        }
    }

    private func flashStudioStatus(_ text: String) {
        studioStatusTask?.cancel()
        studioStatusMessage = text
        studioStatusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            if self?.studioStatusMessage == text {
                self?.studioStatusMessage = nil
            }
        }
    }

    // MARK: - #111 Zero-Audio Internal Test Beat Generator

    private func currentTestBeatParams() -> StudioTestBeatRunner.Params {
        StudioTestBeatRunner.Params(
            preset: preset,
            intensity: Float(intensity),
            editingRig: editingStudioRig,
            isComparingBaseline: isComparingBaseline,
            keyboardLightEnabled: keyboardLightEnabled,
            keyboardLightMode: keyboardLightMode,
            keyboardBrightness: Float(keyboardBrightness),
            keyboardKeepSoftBase: keyboardKeepSoftBase,
            kbBrightnessRevision: kbBrightnessRevision,
            popoverOpen: popoverVisible
        )
    }

    private func syncTestBeatParamsIfRunning() {
        guard isTestBeatRunning else { return }
        testBeatRunner.updateParams(currentTestBeatParams())
    }

    func toggleStudioTestBeat() {
        if isTestBeatRunning {
            stopStudioTestBeat()
        } else {
            startStudioTestBeat()
        }
    }

    private func startStudioTestBeat() {
        guard !isTestBeatRunning else { return }
        if !vibeEngine.isAvailable {
            _ = vibeEngine.openMotor()
            hardwareWarning = vibeEngine.statusMessage
        }
        isTestBeatRunning = true
        reconcileEngineState()
        vibeEngine.resetEnvelopes()

        if keyboardLightEnabled && vibeLightEngine.isAvailable {
            vibeLightEngine.beginOwnershipIfNeeded()
        }

        testBeatRunner.updateParams(currentTestBeatParams())
        let vibeEng = self.vibeEngine
        let lightEng = self.vibeLightEngine

        testBeatRunner.start(
            onAudioTick: { frame, p in
                let studioCfg: StudioPresetConfig? = p.isComparingBaseline ? nil : p.editingRig
                vibeEng.processTick(
                    frame: frame,
                    preset: p.preset,
                    userIntensity: p.intensity,
                    dt: 0.010,
                    velvetFadeInGain: 1.0,
                    studioPreset: studioCfg
                )
                if p.keyboardLightEnabled && lightEng.isAvailable {
                    lightEng.processAudioTick(
                        frame: frame,
                        mode: p.keyboardLightMode,
                        ceiling: p.keyboardBrightness,
                        keepSoftBaseGlow: p.keyboardKeepSoftBase,
                        dt: 0.010,
                        velvetFadeInGain: 1.0,
                        studioPreset: studioCfg,
                        ceilingRevision: p.kbBrightnessRevision
                    )
                }
                let tel = vibeEng.liveTelemetry
                let kbTel = lightEng.liveTelemetry
                return (tel.level, tel.hz, kbTel.level, kbTel.dropBloom)
            },
            onSnapshot: { [weak self] snap in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isTestBeatRunning else { return }
                    self.liveLevel = snap.liveLevel
                    self.liveHz = snap.liveHz
                    self.liveBPM = snap.liveBPM
                    self.liveBeatConfidence = snap.liveBeatConfidence
                    self.beatFlash = snap.beatPulse
                    self.dropBloomFlash = snap.dropBloom
                    self.keyboardLiveLevel = snap.keyboardLevel
                    self.keyboardDropBloom = snap.keyboardDropBloom
                    if !snap.spectrum.isEmpty {
                        self.spectrumBars = snap.spectrum
                    }
                    self.studioScope = snap.scope
                }
            }
        )
    }

    func stopStudioTestBeat() {
        guard isTestBeatRunning || testBeatRunner.isRunning else { return }
        testBeatRunner.stop()
        isTestBeatRunning = false
        vibeEngine.resetEnvelopes()
        studioScope.isTestBeatRunning = false
        reconcileEngineState()
        if activeTapMode == .none {
            liveLevel = 0; liveHz = 0; liveBPM = 0; liveBeatConfidence = 0
            beatFlash = 0; dropBloomFlash = 0
            spectrumBars = Array(repeating: 0, count: 21)
            studioScope = .idle
        }
        if keyboardLightEnabled && !shouldRunKeyboardAudio && !shouldRunCalmBreath {
            vibeLightEngine.releaseAndRestore(animated: true)
        }
    }

    // MARK: - Live Telemetry Console, Trackpad Health & 1-Tap Actuator Self-Test (0.0% Idle CPU)

    private func syncTelemetrySampling() {
        let shouldSample = popoverVisible && activeSection == .telemetry
        if shouldSample {
            startTelemetrySamplingIfNeeded()
        } else {
            stopTelemetrySampling()
        }
    }

    private func startTelemetrySamplingIfNeeded() {
        guard telemetryTimer == nil else { return }
        footprintSampler.reset()
        sampleTelemetryNow()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.popoverVisible, self.activeSection == .telemetry else {
                    self?.stopTelemetrySampling()
                    return
                }
                self.sampleTelemetryNow()
            }
        }
        telemetryTimer = timer
        timer.resume()
    }

    private func stopTelemetrySampling() {
        telemetryTimer?.cancel()
        telemetryTimer = nil
        footprintSampler.reset()
    }

    func sampleTelemetryNow() {
        let now = CACurrentMediaTime()
        let audioDiag = audioAnalyzer.telemetryDiagnostics()
        let linkDiag = vibeLink.telemetryDiagnostics(now: now, bypass: liveMicEnabled || isRingtoneSyncActive)
        let hapticDiag = vibeEngine.telemetryDiagnostics(now: now)
        let lightDiag = vibeLightEngine.telemetryDiagnostics(now: now)
        let footprint = footprintSampler.sample(now: now)

        let sourceLabel: String = {
            if isRingtoneSyncActive { return "RINGTONE" }
            if isDrawMode { return "DRAW" }
            if isTestBeatRunning { return "TEST BEAT" }
            if liveMicEnabled && activeTapMode == .liveMic { return "LIVE MIC" }
            if case .appFocus = activeTapMode { return "APP FOCUS" }
            if activeTapMode == .musicGlobal {
                if case .sleeping = captureState { return "SLEEP" }
                return "SYSTEM"
            }
            if shouldRunCalmBreath { return "BREATH" }
            return "IDLE"
        }()

        let audioActive = (activeTapMode != .none && !audioDiag.isSilent)
        let capHopMs = audioActive ? audioDiag.captureIntervalMs : 0.0
        let dspAndMLMs = audioActive ? (audioDiag.avgDSPComputeMs + audioDiag.tinyMLComputeUs / 1000.0) : 0.0
        let trigMs = max(hapticDiag.lastActuateComputeMs, lightDiag.lastXPCWriteMs)

        var next = telemetrySnapshot
        next.captureSourceLabel = sourceLabel
        next.activePresetLabel = armedStudioRigName.map { "Studio · \($0)" } ?? preset.title
        next.activeLightModeLabel = keyboardLightEnabled ? keyboardLightMode.title : "Off"
        next.audio = audioDiag
        next.link = linkDiag
        next.haptics = hapticDiag
        next.light = lightDiag
        next.latency = PipelineLatencyBreakdown(
            captureHopMs: capHopMs,
            dspAndMLMs: dspAndMLMs,
            triggerMs: trigMs
        )
        next.footprint = footprint
        next.recentEvents = telemetryEventRing.recent(limit: 6)

        let energyNorm = max(audioDiag.subBass, max(audioDiag.kickEnergy, max(audioDiag.rhythmEnergy, audioDiag.vocalEnergy)))
        next.pushHistorySample(
            hapticMs: hapticDiag.lastActuateComputeMs,
            lightLevel: lightDiag.isModulating ? lightDiag.liveLevel : 0,
            audioEnergy: audioDiag.isSilent ? 0 : energyNorm,
            dspMs: dspAndMLMs
        )
        telemetrySnapshot = next
    }

    func runActuatorSelfTest() {
        guard !actuatorSelfTestStage.isRunning else { return }
        let ringRef = telemetryEventRing
        vibeEngine.runActuatorSelfTest(
            onStage: { [weak self] stage in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.actuatorSelfTestStage = stage
                    if self.popoverVisible && self.activeSection == .telemetry {
                        self.sampleTelemetryNow()
                    }
                }
            },
            onStepFired: { label, hz, level, latencyMs in
                ringRef.record(
                    engine: "TEST",
                    kind: "SWEEP",
                    detail: String(format: "%@ · %.0fHz %.2f", label.prefix(4).trimmingCharacters(in: .whitespaces), hz, level),
                    latencyMs: latencyMs
                )
            }
        )
    }

    func copyTelemetryDebugSnapshot() {
        sampleTelemetryNow()
        let report = telemetrySnapshot.formattedDebugSnapshot(selfTest: actuatorSelfTestStage)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(report, forType: .string)
        vibeEngine.playQuickSkipTick()

        telemetryCopiedFeedback = true
        telemetryCopyResetTask?.cancel()
        telemetryCopyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self?.telemetryCopiedFeedback = false
        }
    }

    // MARK: - GitHub Updater (#114)

    func checkForUpdates() {
        guard !updateStatus.isBusy else { return }
        updateResetTask?.cancel()

        _ = updater.checkAndUpdate(
            onStatus: { [weak self] status in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.updateStatus = status
                    switch status {
                    case .upToDate:
                        self.vibeEngine.playUpdaterConfirmation(foundUpdate: false)
                        self.scheduleUpdateStatusReset(afterSeconds: 2.2)
                    case .downloading:
                        self.vibeEngine.playUpdaterConfirmation(foundUpdate: true)
                    case .failed:
                        self.scheduleUpdateStatusReset(afterSeconds: 2.8)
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

    // MARK: - Unified Per-App App Focus Memory (#108)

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

    private func savePerAppBundle(for target: AppFocusTarget, activeLabel: String?) {
        let key = Self.focusPresetKey(for: target, activeLabel: activeLabel)
        let d = UserDefaults.standard
        d.set(preset.rawValue, forKey: VibeDefaultsKeys.focusPresetPrefix + key)
        d.set(keyboardLightMode.rawValue, forKey: VibeDefaultsKeys.focusLightModePrefix + key)
        if let studioID = activeStudioRigID {
            d.set(studioID.uuidString, forKey: VibeDefaultsKeys.focusStudioIDPrefix + key)
        } else {
            d.removeObject(forKey: VibeDefaultsKeys.focusStudioIDPrefix + key)
        }
    }

    private func recallPerAppBundle(for target: AppFocusTarget, activeLabel: String?) {
        let key = Self.focusPresetKey(for: target, activeLabel: activeLabel)
        let d = UserDefaults.standard

        if let rawPreset = d.string(forKey: VibeDefaultsKeys.focusPresetPrefix + key) {
            let remembered = FeelPreset.fromStored(rawPreset)
            if preset != remembered { preset = remembered }
        } else if key == "youtube" && preset != .cinema {
            preset = .cinema
        }

        if let rawLight = d.string(forKey: VibeDefaultsKeys.focusLightModePrefix + key) {
            let rememberedLight = KeyboardLightMode.fromStored(rawLight)
            if keyboardLightMode != rememberedLight { keyboardLightMode = rememberedLight }
        } else if key == "youtube" && keyboardLightMode != .cinemaGlow {
            keyboardLightMode = .cinemaGlow
        }

        if let rawStudio = d.string(forKey: VibeDefaultsKeys.focusStudioIDPrefix + key),
           let uuid = UUID(uuidString: rawStudio),
           studioStore.config(withID: uuid) != nil {
            studioStore.setActiveConfig(id: uuid)
            activeStudioRigID = uuid
        } else if activeStudioRigID != nil {
            studioStore.setActiveConfig(id: nil)
            activeStudioRigID = nil
        }
        updateEngineParams()
    }

    func retryHardwareAndAudio() {
        _ = vibeEngine.openMotor(forceReopen: true)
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

    // MARK: - Event-Driven System Observers

    private var anyFourFingerTapEnabled: Bool {
        fourFingerTapEnabled || kbFourFingerTapEnabled
    }

    private func syncFourFingerTapListener() {
        vibeEngine.setFourFingerTapEnabled(anyFourFingerTapEnabled && !isSystemAsleep)
    }

    private func syncScrollerAndEdgeMonitors() {
        let scrollerOn = macHapticsEnabled
            && enabledMacHapticCategories.contains(.scroller)
            && !isSystemAsleep
            && !isPausedForCall
            && !isPausedForLowPower
        vibeEngine.setScrollerHapticsEnabled(scrollerOn, intensity: Float(macHapticsIntensity))
        macHapticsMonitor.setEdgeBumperSuppressed(isSystemAsleep)
    }

    private func syncMacHapticsMonitor() {
        if macHapticsEnabled && !isSystemAsleep {
            macHapticsMonitor.start()
        } else {
            macHapticsMonitor.stop()
        }
        syncScrollerAndEdgeMonitors()
    }

    private func installSystemObservers() {
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                if wasPaused && !self.isPausedByAutomation { self.vibeEngine.triggerVelvetFadeIn() }
                self.syncScrollerAndEdgeMonitors()
                self.reconcileEngineState()
            }
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isSystemAsleep = true
                self.macHapticsMonitor.recordSystemSleep()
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
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isSystemAsleep = false
                self.isScreenAsleep = false
                self.vibeEngine.handleSystemWake() // VE-2 clean motor & MT re-anchor
                self.vibeLightEngine.handleSystemOrDisplayWake()
                self.syncFourFingerTapListener()
                self.syncMacHapticsMonitor()
                self.vibeEngine.triggerVelvetFadeIn()
                self.reconcileEngineState()
                // #61 Lid-open gentle wake pulse after > 5 min sleep (delayed slightly for motor stabilization)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    _ = self?.macHapticsMonitor.handleSystemWake()
                }
            }
        }

        screenSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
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
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isScreenAsleep = false
                self.vibeLightEngine.handleSystemOrDisplayWake()
                self.reconcileEngineState()
            }
        }

        thermalMonitor.onThermalCriticalChanged = { [weak self] critical in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isThermalCritical = critical
                self.vibeEngine.setThermalCritical(critical)
            }
        }

        callMonitor.onCallStateChange = { [weak self] onCall in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let wasPaused = self.isPausedByAutomation
                self.isOnCall = onCall
                if wasPaused && !self.isPausedByAutomation { self.vibeEngine.triggerVelvetFadeIn() }
                self.syncScrollerAndEdgeMonitors()
                self.reconcileEngineState()
            }
        }

        outputRouteMonitor.onHeadphonesStateChange = { [weak self] connected in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let wasConnected = self.isHeadphonesConnected
                let wasPaused = self.isPausedByAutomation
                self.isHeadphonesConnected = connected
                if !wasConnected && connected {
                    self.macHapticsMonitor.notifyAudioRouteConnected() // #23 AirPods/Headphones connected tap
                }
                if wasPaused && !self.isPausedByAutomation { self.vibeEngine.triggerVelvetFadeIn() }
                self.reconcileEngineState()
            }
        }

        outputRouteMonitor.onOutputDeviceChanged = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.refreshBluetoothSyncStatus()
            }
        }

        ringtoneMonitor.onRingingProcessChange = { [weak self] ringingID in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.ringingProcessID = ringingID
                if ringingID == nil && self.isEnabled {
                    self.vibeEngine.triggerVelvetFadeIn()
                }
                self.reconcileEngineState()
            }
        }

        appFocusMonitor.onFocusChange = { [weak self] snapshot in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let prevLabel = self.appFocusSnapshot.activeAppLabel
                self.appFocusSnapshot = snapshot
                if self.appFocusEnabled,
                   let newLabel = snapshot.activeAppLabel,
                   newLabel != prevLabel {
                    self.recallPerAppBundle(for: self.appFocusTarget, activeLabel: newLabel)
                }
                self.reconcileEngineState()
            }
        }

        macHapticsMonitor.onMacHaptic = { [weak self] kind in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.macHapticsEnabled,
                      !self.isPausedForCall,
                      !self.isPausedForLowPower,
                      !self.isSystemAsleep,
                      !self.isRingtoneSyncActive else { return }
                self.vibeEngine.playMacHaptic(kind, intensity: Float(self.macHapticsIntensity))
            }
        }

        let linkRef = self.vibeLink
        macHapticsMonitor.onTrackTransition = { isGapless in
            linkRef.notifyTrackTransition(isCrossfade: isGapless, at: CACurrentMediaTime())
        }

        let mirrorsRef = self.mirrors
        let eventRingRef = self.telemetryEventRing
        let vibeEngForMac = self.vibeEngine
        vibeEngine.onMacHapticPulse = { [weak self] pulseLevel, pulseHz, badge in
            if mirrorsRef.isTelemetryTabOpen() {
                eventRingRef.record(
                    engine: "HAPTIC",
                    kind: "MAC",
                    detail: String(format: "%@ · %.0fHz", badge, pulseHz),
                    latencyMs: vibeEngForMac.telemetryDiagnostics().lastActuateComputeMs
                )
            }
            guard mirrorsRef.isPopoverOpen() else { return }
            DispatchQueue.main.async { [weak self] in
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
            DispatchQueue.main.async { [weak self] in
                self?.handleFourFingerTapToggle()
            }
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
        // Always watch default output device for Bluetooth sync (#VibeLink) + Headphones connect (#23)
        isHeadphonesConnected = OutputRouteMonitor.currentDefaultIsHeadphonesOrExternal()
        outputRouteMonitor.start()
    }

    private func syncRingtoneMonitor() {
        if ringtoneSyncEnabled {
            ringtoneMonitor.start()
        } else {
            ringtoneMonitor.stop()
            ringingProcessID = nil
        }
    }

    /// VP-2: Unions vocal, cinema & side-FFT requirements across Trackpad, Keyboard Lighting, and Studio!
    private func syncAnalyzerConfig() {
        if isRingtoneSyncActive {
            audioAnalyzer.configure(
                vocalEnabled: false,
                cinemaEnabled: false,
                ringtoneMode: true,
                sideFFTEnabled: false,
                liveMicFilter: liveMicFilterMode,
                visualMode: .ringtone
            )
            return
        }

        let studioActive = (studioStore.effectiveActiveConfig != nil)
        let needVocal = (shouldRunMusicSync && preset.needsVocalDSP)
            || (shouldRunKeyboardAudio && keyboardLightMode.needsVocalDSP)
            || (studioActive && (studioStore.effectiveActiveConfig?.vocalWeight ?? 0) > 0.08)
        let needCinema = (shouldRunMusicSync && preset.needsCinemaDSP)
            || (shouldRunKeyboardAudio && keyboardLightMode.needsCinemaDSP)
        let needSideFFT = (shouldRunMusicSync && preset.needsSideFFT)
            || (shouldRunKeyboardAudio && keyboardLightMode.needsSideFFT)
            || studioActive
            || needVocal
            || needCinema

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
            sideFFTEnabled: needSideFFT,
            liveMicFilter: liveMicFilterMode,
            visualMode: mode
        )
    }

    // MARK: - Unified Dual-Engine Reconciliation

    private func updateEngineParams() {
        let currentInt = Float(intensity)
        let focusAllowsAudio = !isWaitingForFocusedApp
        mirrors.updateParams(
            audioHapticsAllowed: shouldRunMusicSync && focusAllowsAudio,
            keyboardAudioAllowed: shouldRunKeyboardAudio && focusAllowsAudio,
            ringtoneActive: isRingtoneSyncActive,
            liveMicActive: liveMicEnabled,
            intensity: currentInt,
            preset: preset,
            kbBrightness: Float(keyboardBrightness),
            kbBrightnessRevision: kbBrightnessRevision,
            kbMode: keyboardLightMode,
            kbSoftBase: keyboardKeepSoftBase,
            activeStudioConfig: studioStore.effectiveActiveConfig
        )
        vibeEngine.setDrawIntensity(currentInt)
        syncTestBeatParamsIfRunning()
    }

    private func reconcileEngineState() {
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
        syncFourFingerTapListener()

        // 1. VibeLightEngine ownership & Calm Breath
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
            } else if !isTestBeatRunning {
                if !isSystemAsleep && !isScreenAsleep {
                    vibeLightEngine.releaseAndRestore(animated: true)
                }
                keyboardLiveLevel = Float(keyboardBrightness)
                keyboardDropBloom = 0
            }
        }

        // 2. Draw Mode 2.0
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
            activeDrawPadIndex = -1
            drawRippleEnergy = 0
        }

        // 3. Shared AudioAnalyzer Stream (Ringtone > Live Mic > App Focus > System Audio)
        let targetTap: ActiveTapMode
        let tapLabel: String

        if isRingtoneSyncActive, let ringPID = ringingProcessID {
            if !vibeEngine.isAvailable { _ = vibeEngine.openMotor(); hardwareWarning = vibeEngine.statusMessage }
            targetTap = .ringtone(ringPID)
            tapLabel = "VibePAD Ringtone Tap"
        } else if liveMicEnabled && (shouldRunMusicSync || shouldRunKeyboardAudio) {
            if shouldRunMusicSync && !vibeEngine.isAvailable { _ = vibeEngine.openMotor(); hardwareWarning = vibeEngine.statusMessage }
            targetTap = .liveMic
            tapLabel = "VibePAD Live Mic"
        } else if shouldRunMusicSync || shouldRunKeyboardAudio {
            if shouldRunMusicSync && !vibeEngine.isAvailable { _ = vibeEngine.openMotor(); hardwareWarning = vibeEngine.statusMessage }
            if appFocusEnabled {
                let ids = appFocusSnapshot.processIDs
                if ids.isEmpty {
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
            mirrors.resetFrameClock()
            switch targetTap {
            case .none:
                audioAnalyzer.stop()
                vibeLink.reset()
                vibeEngine.resetEnvelopes()
                isCalibratingMic = false
                if !drawRunning {
                    liveLevel = 0; liveHz = 0; liveBPM = 0; liveBeatConfidence = 0
                    isDucked = false; beatFlash = 0; dropBloomFlash = 0; clapFlash = 0
                    spectrumBars = Array(repeating: 0, count: 21)
                }

            case .liveMic:
                syncAnalyzerConfig()
                vibeLink.reset()
                vibeEngine.triggerVelvetFadeIn()
                // VP-3: Do NOT force isCalibratingMic = true before mic permission is granted!
                isCalibratingMic = false
                audioAnalyzer.startLiveMic()

            case .ringtone(let pid):
                vibeEngine.resetEnvelopes()
                vibeLink.reset()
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

        activeBluetoothDelayMs = vibeLink.activeDelayMs(bypass: liveMicEnabled || isRingtoneSyncActive)

        if targetTap == .none && !drawRunning && !calmBreathRunning {
            let pausedVis = (isEnabled && isPausedByAutomation) || (keyboardLightEnabled && isKeyboardPausedByAutomation) || isWaitingForFocusedApp
            onMenuBarPulse?(0, 0, 0, anyEngineEnabled, pausedVis)
        } else if targetTap == .none && (drawRunning || calmBreathRunning) {
            onMenuBarPulse?(0, 0, 0, true, false)
        }
    }

    // MARK: - Single-Pass Dual-Engine + Vibe Link Pipeline (#118 Real dt & #119 Zero-Task Bridge)

    private func wirePipeline() {
        audioAnalyzer.onStateChange = { [weak self] state in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.captureState = state
                switch state {
                case .sleeping, .stopped, .error:
                    self.vibeEngine.stopPitchSyncVocalLoop()
                    self.isCalibratingMic = false
                    if !self.drawRunning {
                        self.liveLevel = 0; self.liveHz = 0; self.liveBPM = 0; self.liveBeatConfidence = 0
                        self.beatFlash = 0; self.dropBloomFlash = 0; self.clapFlash = 0
                        self.spectrumBars = Array(repeating: 0, count: 21)
                    }
                    if self.shouldRunKeyboardAudio {
                        self.vibeLightEngine.settleToUserBrightness()
                        self.keyboardLiveLevel = Float(self.keyboardBrightness)
                        self.keyboardDropBloom = 0
                    }
                    if !self.drawRunning && !self.calmBreathRunning {
                        self.onMenuBarPulse?(0, 0, 0, self.anyEngineEnabled, state == .sleeping)
                    }
                case .active:
                    if !self.isRingtoneSyncActive {
                        self.vibeEngine.triggerVelvetFadeIn()
                    }
                    self.onMenuBarPulse?(0, 0, 0, true, false)
                }
            }
        }

        let mirrorsRef = self.mirrors
        let linkRef = self.vibeLink
        let vibeEng = self.vibeEngine
        let lightEng = self.vibeLightEngine
        let eventRing = self.telemetryEventRing

        final class EventRateLimiter: @unchecked Sendable {
            var lock = os_unfair_lock()
            var lastLogTime: CFTimeInterval = 0
        }
        let eventLimiter = EventRateLimiter()

        audioAnalyzer.onTactileFrame = { [weak self] rawFrame in
            let now = CACurrentMediaTime()
            let snap = mirrorsRef.snapshot()
            let measuredDt = mirrorsRef.measureFrameDt(now: now) // #118 real dt

            var stamped = rawFrame
            stamped.measuredDt = measuredDt

            // Route through Vibe Link (Bluetooth DelayCompensator + 400 ms Velvet Fade-In + Drop Lock)
            let synced = linkRef.processFrame(
                stamped,
                now: now,
                isLiveMic: snap.liveMicActive,
                isRingtone: snap.ringtoneActive
            )
            let frame = synced.frame
            let effectiveFade = synced.velvetFadeInGain * synced.transitionDeclickGain

            let ringActive    = snap.ringtoneActive
            let allowTrackpad = snap.audioHapticsAllowed
            let allowKbLight  = snap.keyboardAudioAllowed
            let userIntensity = snap.intensity
            let currentPreset = snap.preset
            let kbBrightness  = snap.kbBrightness
            let kbMode        = snap.kbMode
            let kbSoftBase    = snap.kbSoftBase
            let studioCfg     = snap.activeStudioConfig
            let popoverOpen   = snap.popoverOpen
            let studioOpen    = snap.studioTabOpen
            let telemetryOpen = snap.telemetryTabOpen

            // 1. Drive VibeLightEngine FIRST (~0.0002 ms XPC)
            if allowKbLight {
                lightEng.processAudioTick(
                    frame: frame,
                    mode: kbMode,
                    ceiling: kbBrightness,
                    keepSoftBaseGlow: kbSoftBase,
                    dt: measuredDt,
                    velvetFadeInGain: effectiveFade,
                    studioPreset: studioCfg,
                    ceilingRevision: snap.kbBrightnessRevision
                )
            }

            // 2. Drive VibeEngine (Trackpad Force Touch actuation)
            if ringActive {
                vibeEng.processRingtoneTick(frame: frame, userIntensity: userIntensity, dt: measuredDt)
            } else if allowTrackpad {
                vibeEng.processTick(
                    frame: frame,
                    preset: currentPreset,
                    userIntensity: userIntensity,
                    dt: measuredDt,
                    velvetFadeInGain: effectiveFade,
                    studioPreset: studioCfg
                )
            }

            guard ringActive || allowTrackpad || allowKbLight else { return }

            let trackTelemetry = (ringActive || allowTrackpad) ? vibeEng.liveTelemetry : (hz: 0.0, level: Float(0), ducked: false, dropBloom: Float(0))
            let kbTelemetry = allowKbLight ? lightEng.liveTelemetry : (level: Float(0), dropBloom: Float(0))

            // Real fired-trigger capture strictly while Telemetry tab is open (0 cost when closed)
            if telemetryOpen && !frame.isSilent {
                os_unfair_lock_lock(&eventLimiter.lock)
                let canLog = (now - eventLimiter.lastLogTime) >= 0.14
                if canLog {
                    var logged = false
                    if synced.dropDetonationLock || frame.dropBloom > 0.42 {
                        eventRing.record(
                            engine: allowTrackpad ? "HAPTIC" : "LIGHT",
                            kind: "DROP",
                            detail: String(format: "%.0fHz · %.2f", max(60, trackTelemetry.hz), trackTelemetry.level),
                            latencyMs: vibeEng.telemetryDiagnostics(now: now).lastActuateComputeMs,
                            at: now
                        )
                        logged = true
                    } else if frame.clapOnset > 0.35 {
                        eventRing.record(
                            engine: "HAPTIC",
                            kind: "CLAP",
                            detail: String(format: "%.0fHz · %.2f", max(60, trackTelemetry.hz), trackTelemetry.level),
                            latencyMs: vibeEng.telemetryDiagnostics(now: now).lastActuateComputeMs,
                            at: now
                        )
                        logged = true
                    } else if frame.kickOnset > 0.30 && (allowTrackpad || allowKbLight) {
                        eventRing.record(
                            engine: allowTrackpad ? "HAPTIC" : "LIGHT",
                            kind: "KICK",
                            detail: allowTrackpad
                                ? String(format: "%.0fHz · %.2f", max(60, trackTelemetry.hz), trackTelemetry.level)
                                : String(format: "%d%% · snap", Int((kbTelemetry.level * 100).rounded())),
                            latencyMs: allowTrackpad
                                ? vibeEng.telemetryDiagnostics(now: now).lastActuateComputeMs
                                : lightEng.telemetryDiagnostics(now: now).lastXPCWriteMs,
                            at: now
                        )
                        logged = true
                    } else if frame.rhythmOnset > 0.34 && (allowTrackpad || allowKbLight) {
                        eventRing.record(
                            engine: allowTrackpad ? "HAPTIC" : "LIGHT",
                            kind: "SNARE",
                            detail: String(format: "%.0fHz · %.2f", max(60, trackTelemetry.hz), trackTelemetry.level),
                            latencyMs: vibeEng.telemetryDiagnostics(now: now).lastActuateComputeMs,
                            at: now
                        )
                        logged = true
                    } else if frame.syllableOnset > 0.35 && currentPreset.needsVocalDSP {
                        eventRing.record(
                            engine: "HAPTIC",
                            kind: "VOCAL",
                            detail: String(format: "f0 %.0fHz", frame.vocalPitchHz),
                            latencyMs: vibeEng.telemetryDiagnostics(now: now).lastActuateComputeMs,
                            at: now
                        )
                        logged = true
                    } else if frame.cinemaImpact > 0.32 && currentPreset == .cinema {
                        eventRing.record(
                            engine: "HAPTIC",
                            kind: "LFE",
                            detail: String(format: "%.0fHz · %.2f", max(60, trackTelemetry.hz), trackTelemetry.level),
                            latencyMs: vibeEng.telemetryDiagnostics(now: now).lastActuateComputeMs,
                            at: now
                        )
                        logged = true
                    }
                    if logged { eventLimiter.lastLogTime = now }
                }
                os_unfair_lock_unlock(&eventLimiter.lock)
            }

            let cap = ringActive ? Float(0.86) : max(0.25, currentPreset.maxStrengthCap)
            let trackMeter = min(1.0, trackTelemetry.level / cap)
            let kbMeter = kbBrightness > 0.01 ? min(1.0, kbTelemetry.level / max(0.05, kbBrightness)) : 0
            let combinedPulse = max(trackMeter, kbMeter * 0.85)
            let isSilentOrZero = frame.isSilent || combinedPulse < 0.015

            let throttle = mirrorsRef.shouldPushThrottle(
                now: now,
                isSilentOrZero: isSilentOrZero,
                popoverOpen: popoverOpen,
                studioOpen: studioOpen,
                trackMeter: trackMeter,
                kbMeter: kbMeter
            )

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
                let riserNow = frame.riserTension
                let bloomNow = max(trackTelemetry.dropBloom, kbTelemetry.dropBloom)
                let bpmNow = frame.beatBPM
                let bpmConf = frame.beatConfidence
                let pushUI = throttle.pushUI
                let pushMenuBar = throttle.pushMenuBar
                let spectrumCopy = pushUI ? frame.spectrum : TactileFrame.emptySpectrum

                let scopeSnapshot: StudioScopeSnapshot? = (pushUI && studioOpen) ? StudioScopeSnapshot(
                    scene: frame.scene,
                    beatBPM: frame.beatBPM,
                    beatPhase: frame.beatPhase,
                    beatConfidence: frame.beatConfidence,
                    isDownbeat: frame.isDownbeat,
                    riserTension: frame.riserTension,
                    dropBloom: frame.dropBloom,
                    activeBluetoothDelayMs: synced.activeDelayMs,
                    sampleRateHz: frame.sampleRateHz,
                    engineFrequencyHz: trackTelemetry.hz,
                    engineOutputLevel: trackTelemetry.level,
                    keyboardBrightnessPct: Int((kbTelemetry.level * 100).rounded()),
                    keyboardALSActive: !allowKbLight,
                    isTestBeatRunning: false,
                    isComparingBaseline: false
                ) : nil

                // #119 Zero-Task lightweight DispatchQueue.main.async telemetry bridge
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if pushUI {
                        self.isCalibratingMic = calibratingNow // VP-3 real mic stream calibration flag
                        self.liveBPM = bpmNow
                        self.liveBeatConfidence = bpmConf
                        self.activeBluetoothDelayMs = synced.activeDelayMs
                        if allowTrackpad || ringActive {
                            self.liveLevel = trackMeter
                            self.liveHz = trackTelemetry.hz
                            self.isDucked = trackTelemetry.ducked
                            if !spectrumCopy.isEmpty {
                                self.spectrumBars = spectrumCopy
                            }
                            self.beatFlash = max(self.beatFlash * 0.76, max(onsetPeak, clapNow))
                            self.dropBloomFlash = max(self.dropBloomFlash * 0.86, trackTelemetry.dropBloom)
                            self.clapFlash = max(self.clapFlash * 0.72, clapNow)
                        }
                        if allowKbLight {
                            self.keyboardLiveLevel = kbTelemetry.level
                            self.keyboardDropBloom = kbTelemetry.dropBloom
                        }
                        if var sc = scopeSnapshot, !self.isTestBeatRunning {
                            sc.isComparingBaseline = self.isComparingBaseline
                            self.studioScope = sc
                        }
                    }
                    if pushMenuBar {
                        self.onMenuBarPulse?(combinedPulse, riserNow, bloomNow, true, frame.isSilent)
                    }
                }
            }
        }

        vibeLightEngine.onExternalBrightnessChange = { [weak self] newHwBrightness in
            DispatchQueue.main.async { [weak self] in
                self?.applyExternalKeyboardBrightness(newHwBrightness)
            }
        }

        vibeLightEngine.onCalmBreathTelemetry = { [weak self] level in
            guard mirrorsRef.isPopoverOpen() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shouldRunCalmBreath else { return }
                self.keyboardLiveLevel = level
                self.keyboardDropBloom = 0
            }
        }

        vibeEngine.onDrawTelemetry = { [weak self] draw in
            let popoverOpen = mirrorsRef.isPopoverOpen()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shouldRunDrawMode else { return }
                self.onMenuBarPulse?(draw.outputLevel, 0, 0, true, false)
                if popoverOpen {
                    self.activeDrawFingers = draw.activeFingers
                    self.activeDrawPadIndex = draw.activePadIndex
                    self.drawRippleEnergy = draw.rippleEnergy
                    self.drawRipplePhase = draw.ripplePhase
                    self.liveLevel = draw.outputLevel
                    self.liveHz = draw.frequencyHz
                    if !draw.spectrum.isEmpty {
                        self.spectrumBars = draw.spectrum
                    }
                    self.beatFlash = max(self.beatFlash * 0.72, draw.outputLevel * 0.8)
                }
            }
        }
    }

    // MARK: - Section Status Readouts (with Live BPM Display)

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

        let bpmPrefix = (liveBeatConfidence >= 0.45 && liveBPM >= 60) ? "\(Int(liveBPM.rounded())) BPM · " : ""

        let prefix: String
        if liveMicEnabled {
            prefix = clapFlash > 0.35 ? "CLAP · " : "MIC · "
        } else if appFocusEnabled {
            prefix = "\(appFocusSnapshot.activeAppLabel ?? appFocusTarget.shortBadge) · "
        } else {
            prefix = bpmPrefix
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
            if appFocusEnabled { return "\(appFocusSnapshot.activeAppLabel ?? appFocusTarget.shortBadge)" }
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
        case .stopped, .sleeping: return "READY · \(macPct)%"
        case .error:              return "PERMISSION"
        case .active:
            let pct = Int((keyboardLiveLevel * 100).rounded())
            let bpmPrefix = (liveBeatConfidence >= 0.45 && liveBPM >= 60) ? "\(Int(liveBPM.rounded())) BPM · " : ""
            if keyboardDropBloom > 0.35 { return "BLOOM · \(pct)%" }
            if liveMicEnabled { return "MIC · \(pct)%" }
            return "\(bpmPrefix)\(pct)%"
        }
    }
}
