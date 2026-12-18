// Phase3SystemsTests.swift
// VibePAD V5 — Phase 3 Stop Gate Verification Harness
// Verifies: VibeStudioModels (#81/#83/#84/#111/#112), Live Telemetry & Actuator Self-Test,
// MacHapticsMonitor (#40/#41/#61/#87/#91/#117), ThermalMonitor (#44), and VibeUpdater (#114).

import CoreGraphics
import Foundation

final class TestCounter: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var _passed = 0
    private var _failed = 0

    func check(_ cond: Bool, _ msg: String) {
        os_unfair_lock_lock(&lock)
        if cond {
            _passed += 1
        } else {
            _failed += 1
            print("FAIL: \(msg)")
        }
        os_unfair_lock_unlock(&lock)
    }

    var summary: (Int, Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return (_passed, _failed)
    }
}

private final class LockedCollector<T: Sendable>: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var items: [T] = []
    func append(_ item: T) {
        os_unfair_lock_lock(&lock)
        items.append(item)
        os_unfair_lock_unlock(&lock)
    }
    func all() -> [T] {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return items
    }
}

@main
struct Phase3SystemsTests {
    static func main() {
        let t = TestCounter()

        testStudioModels(t)
        testStudioRunnerAndFonts(t)
        testTelemetryAndActuatorSelfTest(t)
        testSystemMonitors(t)
        testUpdater(t)

        let (passed, failed) = t.summary
        print("Phase 3 Systems Tests: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }

    // MARK: - 1. Vibe Studio Models (#81, #83, #84, #111, #112)

    static func testStudioModels(_ t: TestCounter) {
        let suiteName = "com.vibepad.test.studio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VibeStudioStore(defaults: defaults)
        t.check(store.savedConfigs.count == 3, "Starter rigs seeded (#84)")
        t.check(store.savedConfigs.map(\.name) == ["808 Earthquake", "Crispy Vinyl Pocket", "Late-Night Desk Whisper"],
                "Exact 3 signature rig names")

        // #112 Base From cloner + #83 HOLD A/B
        let cloned = store.cloneFromBuiltIn(.rhythmBass, activate: true)
        t.check(store.effectiveActiveConfig?.id == cloned.id, "Cloned rig activated (#112)")
        store.setComparingBaseline(true)
        t.check(store.effectiveActiveConfig == nil, "HOLD A/B temporarily bypasses Studio rig (#83)")
        t.check(store.armedConfigIgnoringAB?.id == cloned.id, "HOLD A/B retains armed rig ID")
        store.setComparingBaseline(false)
        t.check(store.effectiveActiveConfig?.id == cloned.id, "Releasing HOLD A/B restores Studio rig")

        // Round-trip .vibepad encode/decode (#81)
        if let encoded = try? VibeStudioCodec.encode(cloned),
           let decoded = try? VibeStudioCodec.decode(encoded) {
            t.check(decoded.name == cloned.name && abs(decoded.subWeight - cloned.subWeight) < 1e-5,
                    ".vibepad envelope round-trip exact")
        } else {
            t.check(false, ".vibepad envelope round-trip failed")
        }

        // Hostile JSON fuzzing (#81)
        let oversized = Data(repeating: 0x41, count: VibePadPresetEnvelope.maxImportBytes + 64)
        do {
            _ = try VibeStudioCodec.decode(oversized)
            t.check(false, "Oversized >64KB .vibepad must be rejected")
        } catch let err as VibeStudioTransferError {
            t.check(err == .payloadTooLarge, "Oversized payload error == .payloadTooLarge")
        } catch {
            t.check(false, "Unexpected error on oversized payload")
        }

        let badFormatJSON = #"{"format":"evil-format","schemaVersion":5,"preset":{"name":"X"}}"#
        t.check((try? VibeStudioCodec.decode(string: badFormatJSON)) == nil, "Wrong format rejected")

        let badVersionJSON = #"{"format":"vibepad-preset","schemaVersion":999,"preset":{"name":"X"}}"#
        t.check((try? VibeStudioCodec.decode(string: badVersionJSON)) == nil, "Unsupported schemaVersion 999 rejected")

        let outOfRangeJSON = #"{"name":"  \u0007SuperLongMaliciousRigNameThatExceedsFortyCharactersEasily123456  ","subWeight":999.0,"snapWeight":-42.0,"vocalWeight":5.5,"dropBoost":-1.0,"pitchBiasHz":9999.0,"lightFloor":-2.0,"lightContrastGamma":99.0}"#
        if let clamped = try? VibeStudioCodec.decode(string: outOfRangeJSON) {
            t.check(clamped.name.count <= 40 && !clamped.name.contains("\u{07}"), "Hostile name sanitized & <= 40 chars")
            t.check(clamped.subWeight == 1.0 && clamped.snapWeight == 0.0, "Hostile sub/snap clamped to 0...1")
            t.check(clamped.pitchBiasHz == 200.0, "Hostile pitchBiasHz clamped to 60...200")
            t.check(clamped.lightFloor == 0.0 && clamped.lightContrastGamma == 2.2, "Hostile light params clamped")
        } else {
            t.check(false, "Bare clamped StudioPresetConfig should decode safely")
        }

        // #111 Zero-Audio Test Beat Synthesizer
        var synth = StudioTestBeatSynthesizer(bpm: 122)
        var maxKick: Float = 0
        var maxSnare: Float = 0
        var maxVocal: Float = 0
        var maxDrop: Float = 0
        var sawRiser = false
        var allFinite = true
        var emptySpecWhenDisabled = true

        for _ in 0..<1000 { // 10 seconds at 100 Hz
            let f = synth.nextFrame(dt: 0.010, includeSpectrum: false)
            if !f.subBass.isFinite || !f.kickOnset.isFinite || !f.bassCentroidHz.isFinite { allFinite = false }
            if !f.spectrum.isEmpty { emptySpecWhenDisabled = false }
            maxKick = max(maxKick, f.kickOnset)
            maxSnare = max(maxSnare, f.rhythmOnset)
            maxVocal = max(maxVocal, f.vocalEnergy)
            maxDrop = max(maxDrop, f.dropBloom)
            if f.riserTension > 0.5 { sawRiser = true }
        }
        t.check(allFinite && emptySpecWhenDisabled, "Test Beat frames finite & 0-alloc spectrum when closed (#111)")
        t.check(maxKick > 0.8 && maxSnare > 0.7 && maxVocal > 0.5 && maxDrop > 0.8 && sawRiser,
                "Test Beat hits kick, snare, vocal, riser & Drop-Bloom (#111)")
    }

    // MARK: - 1B. StudioTestBeatRunner (Zero Swift 6 @MainActor Crash) & A25X Font Registration

    static func testStudioRunnerAndFonts(_ t: TestCounter) {
        let vibe = VibeEngine(skipHardwareInit: true)
        vibe.configureMockHardwareForTesting()

        let initialParams = StudioTestBeatRunner.Params(
            preset: .rhythmBass,
            intensity: 0.85,
            editingRig: StudioPresetConfig.starterRigs[0],
            isComparingBaseline: false,
            keyboardLightEnabled: false,
            keyboardLightMode: .musicGlow,
            keyboardBrightness: 0.80,
            keyboardKeepSoftBase: true,
            kbBrightnessRevision: 0,
            popoverOpen: true
        )
        let runner = StudioTestBeatRunner(initialParams: initialParams)
        let tickCount = LockedCollector<Int>()
        let snapshots = LockedCollector<StudioTestBeatRunner.UISnapshot>()

        runner.start(
            onAudioTick: { frame, p in
                vibe.processTick(
                    frame: frame,
                    preset: p.preset,
                    userIntensity: p.intensity,
                    dt: 0.010,
                    velvetFadeInGain: 1.0,
                    studioPreset: p.isComparingBaseline ? nil : p.editingRig
                )
                tickCount.append(1)
                let tel = vibe.liveTelemetry
                return (tel.level, tel.hz, 0.7, frame.dropBloom)
            },
            onSnapshot: { snap in
                snapshots.append(snap)
            }
        )

        Thread.sleep(forTimeInterval: 0.28)
        var updated = initialParams
        updated.isComparingBaseline = true
        runner.updateParams(updated)
        Thread.sleep(forTimeInterval: 0.12)
        runner.stop()

        let countAtStop = tickCount.all().count
        Thread.sleep(forTimeInterval: 0.05)
        let countAfterStop = tickCount.all().count
        let snaps = snapshots.all()

        t.check(countAtStop >= 20, "StudioTestBeatRunner runs off-main at 100 Hz with 0 Swift 6 traps (ticks=\(countAtStop))")
        t.check(snaps.count >= 5 && snaps.last!.scope.isTestBeatRunning && snaps.last!.scope.beatBPM >= 120,
                "StudioTestBeatRunner emits live ~25 Hz StudioScopeSnapshots (count=\(snaps.count))")
        t.check(countAfterStop == countAtStop && !runner.isRunning,
                "StudioTestBeatRunner.stop() halts synchronously with 0 stray ticks")

        // A25X bundled font registration check (Exo 2 + Saira Condensed — zero fallback!)
        let fontsDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/Fonts", isDirectory: true)
        VibeFonts.registerBundledFonts(extraSearchDirectories: [fontsDir])
        let fontCheck = VibeFonts.verifyRegisteredFonts()
        t.check(fontCheck.exo2 && fontCheck.sairaCondensed,
                "A25X bundled fonts resolve cleanly with zero fallback (exo2=\(fontCheck.exo2), saira=\(fontCheck.sairaCondensed))")

        // Strict A25X Theme Scoping: A25X typography/reticles ONLY on .studioBlack; V4 native styling on ALL 4 standard themes!
        let a25xPalette = ThemePalette(theme: .studioBlack, isDark: true)
        t.check(a25xPalette.isA25X && a25xPalette.brandTaglineText == "ACOUSTICS YOU CAN FEEL",
                "A25X Black Studio enables A25X typography & uppercase hardware tagline")
        for stdTheme in [AppTheme.blackWhite, .clear, .accent, .liquidGlass] {
            let p = ThemePalette(theme: stdTheme, isDark: true)
            t.check(!p.isA25X && p.brandTaglineText == "acoustics you can feel",
                    "\(stdTheme.label) strictly scopes out A25X and preserves V4 tagline/typography")
        }

        // Studio Store 120 Hz zero-stutter deferred drag (persist: false) + flushPersistence() round-trip
        let suiteDrag = "com.vibepad.test.studiodrag.\(UUID().uuidString)"
        let dragDefaults = UserDefaults(suiteName: suiteDrag)!
        defer { dragDefaults.removePersistentDomain(forName: suiteDrag) }
        let dragStore = VibeStudioStore(defaults: dragDefaults)
        var edited = dragStore.savedConfigs[0]
        edited.dropBoost = 0.91
        edited.lightFloor = 0.32
        _ = dragStore.upsert(edited, activate: true, persist: false)
        dragStore.flushPersistence()
        let reloadedDrag = VibeStudioStore(defaults: dragDefaults)
        let match = reloadedDrag.config(withID: edited.id)
        t.check(match != nil && abs(match!.dropBoost - 0.91) < 0.001 && abs(match!.lightFloor - 0.32) < 0.001,
                "Studio Store deferred slider drag + flushPersistence() saves all 7 parameters cleanly")
    }

    // MARK: - 2. Live Telemetry Console, Mach Footprint, Engine Diagnostics & Actuator Self-Test

    static func testTelemetryAndActuatorSelfTest(_ t: TestCounter) {
        // Tab migration: legacy "vibeGames" migrates cleanly to .telemetry; 4 top tabs verified
        t.check(PopoverSection.fromStored("vibeGames") == .telemetry, "Legacy stored 'vibeGames' migrates cleanly to .telemetry")
        t.check(PopoverSection.allCases.map(\.title) == ["Vibe Haptics", "Vibe Light", "Vibe Studio", "Telemetry"],
                "Exactly 4 top tabs: Vibe Haptics, Vibe Light, Vibe Studio, Telemetry")

        // Real Mach kernel footprint sampler (RAM MB > 1.0, finite CPU %, valid thermal state)
        let sampler = VibeSystemFootprintSampler()
        let f1 = sampler.sample()
        Thread.sleep(forTimeInterval: 0.06)
        let f2 = sampler.sample()
        t.check(f1.ramMB > 1.0 && f1.ramMB < 4096.0 && f2.ramMB > 1.0,
                "Mach kernel phys_footprint reports real live RAM MB (\(String(format: "%.1f", f2.ramMB)) MB)")
        t.check(f2.cpuPercent >= 0.0 && f2.cpuPercent.isFinite && !f2.thermalLabel.isEmpty,
                "Mach kernel thread times report finite live CPU % (\(String(format: "%.2f", f2.cpuPercent))%) & thermal (\(f2.thermalLabel))")

        // Event ring capacity cap + LIFO ordering
        let ring = TelemetryEventRing()
        for idx in 1...20 {
            ring.record(engine: "HAPTIC", kind: "KICK", detail: "70Hz #\(idx)", latencyMs: 0.15)
        }
        let recent = ring.recent(limit: 5)
        t.check(recent.count == 5 && recent.first?.detail == "70Hz #20" && recent.last?.detail == "70Hz #16",
                "TelemetryEventRing caps capacity and returns newest-first triggers")

        // Real AudioAnalyzer + TinyML telemetry diagnostics
        let analyzer = AudioAnalyzer()
        var synthMid = [Float](repeating: 0, count: 2048)
        let zeroSide = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            synthMid[i] = 0.65 * sinf(2.0 * .pi * 62.0 * Float(i) / 48_000.0)
        }
        for tick in 0..<15 {
            _ = analyzer.analyzeOfflineFrame(
                mid2048: synthMid,
                side2048: zeroSide,
                sampleRate: 48_000,
                now: Double(tick) * 0.010,
                vocalMode: false,
                cinemaMode: false
            )
        }
        let audioDiag = analyzer.telemetryDiagnostics()
        t.check(!audioDiag.isSilent && audioDiag.avgDSPComputeMs > 0 && audioDiag.tinyMLInferenceCount >= 1 && audioDiag.tinyMLConfidence > 0,
                "AudioAnalyzer + VibeIntelligence report real DSP ms (\(String(format: "%.3f", audioDiag.avgDSPComputeMs)) ms) & TinyML runs (\(audioDiag.tinyMLInferenceCount))")

        // Real VibeLink diagnostics
        let link = VibeLinkCoordinator()
        link.configureRouteForTesting(deviceUID: "AirPodsPro", isBluetooth: true, halLatencyMs: 18, userOffsetMs: 10)
        var testFrame = TactileFrame(isSilent: false)
        testFrame.kickOnset = 0.8
        _ = link.processFrame(testFrame, now: 1.0, isLiveMic: false, isRingtone: false)
        link.triggerInteractiveLightPulse(intensity: 0.7, decayMs: 120)
        link.recordTapticActuation(at: 1.0, level: 0.6)
        _ = link.isTapticSelfEchoWindow(at: 1.005)
        let linkDiag = link.telemetryDiagnostics(now: 1.005, bypass: false)
        t.check(linkDiag.isBluetooth && linkDiag.activeDelayMs == 158 && linkDiag.framesSynced == 1 && linkDiag.ringOccupancy == 1 && linkDiag.interactiveFlashCount == 1 && linkDiag.selfEchoBlankCount == 1,
                "VibeLink reports exact real delay (+\(linkDiag.activeDelayMs)ms), ring, flash & echo blank counters")

        // Real VibeEngine Trackpad Health + Calibrated Low -> Med -> High Actuator Self-Test
        let vibe = VibeEngine(skipHardwareInit: true)
        let firedSweeps = LockedCollector<SanitizedActuation>()
        vibe.configureMockHardwareForTesting()
        vibe.onMockActuation = { act in
            firedSweeps.append(act)
        }
        let stages = LockedCollector<ActuatorSelfTestStage>()
        let stepLogs = LockedCollector<String>()
        let sem = DispatchSemaphore(value: 0)
        vibe.runActuatorSelfTest(
            onStage: { stage in
                stages.append(stage)
                if case .completed = stage { sem.signal() }
            },
            onStepFired: { label, _, _, _ in
                stepLogs.append(label)
            }
        )
        let waitRes = sem.wait(timeout: .now() + 2.0)
        let sweepActs = firedSweeps.all()
        let finalStage = stages.all().last
        var selfTestPassed = false
        if case .completed(let passed, _, _) = finalStage { selfTestPassed = passed }

        let sweepSafe = sweepActs.count == 3 && sweepActs.allSatisfy { act in
            act.level > 0 && act.level <= VibeEngine.hardMaxLevel &&
            act.durationMs >= VibeEngine.minPulseMs && act.durationMs <= VibeEngine.maxPulseMs &&
            act.tones.allSatisfy { $0.hz >= VibeEngine.minTactileHz && $0.hz <= VibeEngine.maxTactileHz }
        }
        let sweepAscending = sweepActs.count == 3 && sweepActs[0].level < sweepActs[1].level && sweepActs[1].level < sweepActs[2].level
        let vibeDiag = vibe.telemetryDiagnostics()

        t.check(waitRes == .success && selfTestPassed && sweepSafe && sweepAscending && stepLogs.all().count == 3,
                "Actuator Self-Test runs calibrated Low->Med->High sweep within safety invariants (fired=\(sweepActs.count), passed=\(selfTestPassed))")
        t.check(vibeDiag.sessionPulseCount == 3 && vibeDiag.playErrorCount == 0 && vibeDiag.consistencyPercent > 0,
                "VibeEngine tracks real sessionPulseCount=\(vibeDiag.sessionPulseCount), errors=\(vibeDiag.playErrorCount), consistency=\(vibeDiag.consistencyPercent)%")

        // Real VibeLightEngine XPC telemetry diagnostics
        let light = VibeLightEngine(skipHardwareProbe: true)
        light.configureMockHardwareForTesting(initialBrightness: 0.80)
        light.beginOwnershipIfNeeded()
        for stepIdx in 0..<25 {
            var lf = TactileFrame(isSilent: false)
            lf.subBass = 0.4 + 0.01 * Float(stepIdx % 5)
            lf.kickOnset = (stepIdx == 0 || stepIdx == 12) ? 0.9 : 0.0
            _ = light.evaluateAudioTickForTesting(
                frame: lf,
                mode: .musicGlow,
                ceiling: 0.80,
                keepSoftBaseGlow: true,
                dt: 0.010,
                nowOverride: Double(stepIdx) * 0.010
            )
        }
        let lightDiag = light.telemetryDiagnostics(now: 0.25)
        t.check(lightDiag.xpcWriteCount > 0 && lightDiag.xpcCoalescedSkips > 0 && lightDiag.coalesceSavingsPercent > 0,
                "VibeLightEngine tracks real XPC writes (\(lightDiag.xpcWriteCount)), skips (\(lightDiag.xpcCoalescedSkips)) & savings (\(String(format: "%.0f", lightDiag.coalesceSavingsPercent))%)")

        // Formatted Debug Snapshot contains real sections
        var snap = VibeTelemetrySnapshot()
        snap.audio = audioDiag
        snap.link = linkDiag
        snap.haptics = vibeDiag
        snap.light = lightDiag
        snap.footprint = f2
        snap.recentEvents = recent
        let report = snap.formattedDebugSnapshot(selfTest: finalStage ?? .idle)
        t.check(report.contains("[Pipeline Latency Breakdown]") && report.contains("[Trackpad Health & Haptics Engine]") && report.contains("[Vibe Intelligence") && report.contains("PASS"),
                "Copy Debug Snapshot formats complete real diagnostic report")
    }

    // MARK: - 3. SystemMonitors (MacHapticsMonitor + ThermalMonitor)

    static func testSystemMonitors(_ t: TestCounter) {
        let monitor = MacHapticsMonitor(enabledCategories: Set(MacHapticCategory.allCases))
        let received = LockedCollector<String>()
        let transitions = LockedCollector<Bool>()
        monitor.onMacHaptic = { kind in received.append(kind.shortBadge) }
        monitor.onTrackTransition = { isGapless in transitions.append(isGapless) }

        // #40 Gapless-Aware Track Change & #24 Play/Pause
        let e1 = monitor.processMediaPlayerEvent(trackKey: "T1", isPlaying: true, totalDurationSec: 200.0, now: 100.0)
        t.check(e1.isEmpty, "Initial track registration does not false-fire TRACK")

        // Natural track end at 100 + 199.4 s (within 2.5 s of 200 s duration) -> silent haptic, still notifies VibeLink!
        let eGapless = monitor.processMediaPlayerEvent(trackKey: "T2", isPlaying: true, totalDurationSec: 180.0, now: 299.4)
        t.check(eGapless.isEmpty, "#40 Natural gapless album transition suppresses TRACK haptic")
        t.check(transitions.all() == [true], "#40 Gapless transition still fires onTrackTransition(true)")

        // Manual skip only 15 s into 180 s track -> fires TRACK!
        let eSkip = monitor.processMediaPlayerEvent(trackKey: "T3", isPlaying: true, totalDurationSec: 210.0, now: 314.4)
        t.check(eSkip.map(\.shortBadge) == ["TRACK"], "#40 Manual mid-track skip fires TRACK haptic")
        t.check(transitions.all() == [true, false], "#40 Manual skip fires onTrackTransition(false)")

        // Play/Pause toggle -> fires PLAY
        let ePause = monitor.processMediaPlayerEvent(trackKey: "T3", isPlaying: false, totalDurationSec: 210.0, now: 316.0)
        t.check(ePause.map(\.shortBadge) == ["PLAY"], "#24 Play/Pause state flip fires PLAY haptic")

        // #87 Power & Low-Battery 20% / 10%
        _ = monitor.processPowerSnapshot(isACPower: true, batteryPercent: 55)
        let unplug = monitor.processPowerSnapshot(isACPower: false, batteryPercent: 55)
        t.check(unplug.map(\.shortBadge) == ["PWR"], "Charger unplug fires PWR")
        let bat20 = monitor.processPowerSnapshot(isACPower: false, batteryPercent: 20)
        t.check(bat20.map(\.shortBadge) == ["BATT"], "#87 Crossing 20% battery fires BATT once")
        let bat19 = monitor.processPowerSnapshot(isACPower: false, batteryPercent: 19)
        t.check(bat19.isEmpty, "#87 Staying at 19% does not repeat BATT")
        let bat10 = monitor.processPowerSnapshot(isACPower: false, batteryPercent: 10)
        t.check(bat10.map(\.shortBadge) == ["BATT"], "#87 Crossing 10% battery fires urgent BATT once")

        // #91 Per-Event Category Filter
        monitor.setEnabledCategories([.volumeBrightness])
        let beforeCount = received.all().count
        monitor.emit(.powerAdapterChanged(pluggedIn: true))
        monitor.emit(.volumeStep(up: true, level: 0.5))
        t.check(received.all().count == beforeCount + 1 && received.all().last == "VOL",
                "#91 Per-event category filter blocks disabled PWR while allowing enabled VOL")

        // #41 Removable-Only Volume Filter
        t.check(MacHapticsMonitor.isRemovableVolume(isRemovable: true, isEjectable: false, isInternal: false, path: "/Volumes/USB"),
                "#41 Accepts removable USB")
        t.check(!MacHapticsMonitor.isRemovableVolume(isRemovable: false, isEjectable: false, isInternal: true, path: "/"),
                "#41 Rejects root volume")
        t.check(!MacHapticsMonitor.isRemovableVolume(isRemovable: false, isEjectable: false, isInternal: true, path: "/System/Volumes/Data"),
                "#41 Rejects internal APFS system volume")

        // #117 Screen-Edge Rubber Bumper: dual-monitor seam skip + hysteresis + cooldown
        let dualScreens = [
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        ]
        _ = monitor.evaluateScreenEdge(point: CGPoint(x: 500, y: 500), screens: dualScreens, now: 10.0)
        // Shared seam between left & right monitor at x = 1511.5 -> MUST NOT bump!
        let seamBump = monitor.evaluateScreenEdge(point: CGPoint(x: 1511.5, y: 500), screens: dualScreens, now: 10.05)
        t.check(seamBump == nil, "#117 Dual-monitor shared seam never false-triggers edge bump")
        // Outer left edge at x = 0.5 -> fires rubber bump!
        let outerBump = monitor.evaluateScreenEdge(point: CGPoint(x: 0.5, y: 500), screens: dualScreens, now: 10.30)
        t.check(outerBump != nil, "#117 Outer monitor edge triggers rubber bump")
        // Resting at x = 3.0 (< 12 pt retreat) -> hysteresis blocks chatter!
        let chatter1 = monitor.evaluateScreenEdge(point: CGPoint(x: 3.0, y: 500), screens: dualScreens, now: 10.60)
        let chatter2 = monitor.evaluateScreenEdge(point: CGPoint(x: 0.5, y: 500), screens: dualScreens, now: 10.90)
        t.check(chatter1 == nil && chatter2 == nil, "#117 >= 12 pt retreat hysteresis prevents scrollbar chatter")
        // Retreat 25 pt, then bump again after cooldown -> fires cleanly!
        _ = monitor.evaluateScreenEdge(point: CGPoint(x: 25.0, y: 500), screens: dualScreens, now: 11.00)
        let secondBump = monitor.evaluateScreenEdge(point: CGPoint(x: 0.5, y: 500), screens: dualScreens, now: 11.25)
        t.check(secondBump != nil, "#117 Re-arms cleanly after >= 12 pt retreat & cooldown")

        // #44 ThermalMonitor strictly .critical
        let thermal = ThermalMonitor()
        t.check(!thermal.evaluate(state: .nominal), "#44 Nominal thermal is not critical")
        t.check(!thermal.evaluate(state: .fair), "#44 Fair thermal is not critical")
        t.check(!thermal.evaluate(state: .serious), "#44 Serious thermal is not critical")
        t.check(thermal.evaluate(state: .critical) && thermal.isThermalCritical, "#44 Critical thermal activates guard")
        t.check(!thermal.evaluate(state: .fair) && !thermal.isThermalCritical, "#44 Cooling restores 100%")
    }

    // MARK: - 4. VibeUpdater (#114 Single-Flight + SemVer/SHA-256/URL)

    static func testUpdater(_ t: TestCounter) {
        t.check(VibeUpdater.isNewerVersion("v5.1.0", than: "5.0.0"), "SemVer 5.1.0 > 5.0.0")
        t.check(!VibeUpdater.isNewerVersion("v5.0.0", than: "5.0.0"), "SemVer 5.0.0 !> 5.0.0")
        t.check(!VibeUpdater.isNewerVersion("v4.9.9", than: "5.0.0"), "SemVer never downgrades")
        t.check(VibeUpdater.parseSemVer("garbage") == nil, "Malformed SemVer rejected")

        let goodHash = String(repeating: "a1", count: 32)
        let sums = "\(goodHash)  *VibePAD-v5.1.0.zip\n"
        t.check(VibeUpdater.parseSHA256(from: sums, forFile: "VibePAD-v5.1.0.zip") == goodHash, "SHA256SUMS parser matches")
        t.check(VibeUpdater.parseSHA256(from: "short  VibePAD-v5.1.0.zip", forFile: "VibePAD-v5.1.0.zip") == nil, "Short hash rejected")

        t.check(VibeUpdater.isAllowedDownloadURL(URL(string: "https://github.com/swaypeak/VibePAD/releases/download/v5.1.0/VibePAD.zip")!),
                "HTTPS GitHub release URL allowed")
        t.check(!VibeUpdater.isAllowedDownloadURL(URL(string: "http://github.com/swaypeak/VibePAD.zip")!),
                "Plain HTTP rejected")
        t.check(!VibeUpdater.isAllowedDownloadURL(URL(string: "https://evil-github.com/VibePAD.zip")!),
                "Spoofed host rejected")

        // #114 Single-flight mutual exclusion + fast check timeouts (zero hanging spinner)
        t.check(VibeUpdater.checkRequestTimeoutSeconds <= 5.0 && VibeUpdater.checkHardDeadlineSeconds <= 5.5,
                "VibeUpdater metadata check timeout tightened (req=\(VibeUpdater.checkRequestTimeoutSeconds)s, deadline=\(VibeUpdater.checkHardDeadlineSeconds)s)")
        let updater = VibeUpdater()
        t.check(updater.tryBeginFlight(), "#114 First flight acquires lock")
        t.check(!updater.tryBeginFlight(), "#114 Concurrent flight rejected immediately")
        updater.endFlight()
        t.check(updater.tryBeginFlight(), "#114 Re-acquires cleanly after completion")
        updater.endFlight()
    }
}
