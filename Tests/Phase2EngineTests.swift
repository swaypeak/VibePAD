// Tests/Phase2EngineTests.swift
// VibePAD V5 — Stop Gate 2 Comprehensive Safety, Calibration, XPC Coalescing, 50k Soak & 8-Thread TSan Suite

import Darwin
import Foundation
import QuartzCore

// MARK: - Thread-Safe Test Counter

private final class Gate2Counter: @unchecked Sendable {
    static let shared = Gate2Counter()
    private let lock = NSLock()
    private(set) var passed = 0
    private(set) var failed = 0

    func record(_ ok: Bool, _ message: String) {
        lock.lock()
        if ok { passed += 1 } else { failed += 1 }
        lock.unlock()
        if !ok { fputs("FAIL: \(message)\n", stderr) }
    }
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    Gate2Counter.shared.record(condition(), message)
}

private struct FuzzRNG {
    var s: UInt64
    init(_ seed: UInt64) { s = seed == 0 ? 0x123456789ABCDEF : seed }
    mutating func next() -> UInt64 {
        s ^= s >> 12; s ^= s << 25; s ^= s >> 27
        return s &* 2685821657736338717
    }
    mutating func unit() -> Float {
        Float(Double(next() >> 11) * (1.0 / Double(1 << 53)))
    }
}

private func currentRSSMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Double(info.resident_size) / (1024.0 * 1024.0)
}

private func verifyActuationInvariants(_ a: SanitizedActuation, preset: FeelPreset?, isStudio: Bool, allowVocal: Bool? = nil) -> Bool {
    let maxCap: Float
    if isStudio {
        maxCap = kVibeHardMaxLevel
    } else if let p = preset {
        maxCap = min(p.maxStrengthCap, kVibeHardMaxLevel)
    } else {
        maxCap = kVibeHardMaxLevel
    }
    guard a.level.isFinite && a.level >= 0 && a.level <= maxCap + 1e-5 else { return false }
    guard a.durationMs.isFinite && a.durationMs >= kVibeMinPulseMs - 1e-6 && a.durationMs <= kVibeMaxPulseMs + 1e-6 else { return false }
    guard !a.tones.isEmpty else { return false }
    let vocalAllowed = allowVocal ?? (!isStudio && (preset == .lyrics || preset == .fullSong))
    let maxHz = vocalAllowed ? kVibeMaxVocalHz : kVibeMaxTactileHz
    var ampSum = 0.0
    for t in a.tones {
        guard t.hz.isFinite && t.hz >= kVibeMinTactileHz - 1e-6 && t.hz <= maxHz + 1e-6 else { return false }
        guard t.amp.isFinite && t.amp >= 0 else { return false }
        ampSum += t.amp
    }
    return abs(ampSum - 1.0) < 1e-5
}

// MARK: - 1. 100,000-Frame Hardware Safety Chaos Fuzz (Tier 2)

private func test100kSafetyFuzz() {
    #if TSAN
    let iterations = 12_000
    print("-> [1/5] Hardware Safety Chaos Fuzz (\(iterations) frames under TSan)...")
    #else
    let iterations = 100_000
    print("-> [1/5] 100,000-Frame Hardware Safety Chaos Fuzz (All 6 Presets, 6 Light Modes & Studio)...")
    #endif

    let vibe = VibeEngine(skipHardwareInit: true)
    vibe.configureMockHardwareForTesting()
    let light = VibeLightEngine(skipHardwareProbe: true)
    light.configureMockHardwareForTesting(initialBrightness: 0.85)

    var rng = FuzzRNG(0x5A5A_F00D)
    let hostileF: [Float] = [.nan, .infinity, -.infinity, Float.leastNonzeroMagnitude, -Float.leastNonzeroMagnitude, 1e9, -1e9, -0.5, 0, 0.5, 1.0, 2.5]
    let hostileD: [Double] = [.nan, .infinity, -.infinity, -500, 0, 50, 78, 180, 1200, 99999]
    let presets = FeelPreset.allCases
    let modes = KeyboardLightMode.allCases
    let rigs = StudioPresetConfig.starterRigs

    var safetyViolations = 0
    var lightViolations = 0

    for i in 0..<iterations {
        let h1 = hostileF[Int(rng.next() % UInt64(hostileF.count))]
        let h2 = hostileF[Int(rng.next() % UInt64(hostileF.count))]
        let h3 = hostileF[Int(rng.next() % UInt64(hostileF.count))]
        let d1 = hostileD[Int(rng.next() % UInt64(hostileD.count))]
        let d2 = hostileD[Int(rng.next() % UInt64(hostileD.count))]

        // Direct sanitizeActuation fuzz
        let allowVoc = (i % 3 == 0)
        if let clean = VibeEngine.sanitizeActuation(
            tones: [(d1, Double(h1)), (d2, Double(h2))],
            durationMs: d1,
            level: h3,
            allowVocalFormants: allowVoc
        ) {
            if !verifyActuationInvariants(clean, preset: nil, isStudio: false, allowVocal: allowVoc) {
                safetyViolations += 1
            }
        }

        var frame = TactileFrame()
        frame.isSilent = (i % 19 == 0)
        frame.subBass = h1; frame.kickEnergy = h2; frame.kickOnset = h3
        frame.rhythmEnergy = h1; frame.rhythmOnset = h2; frame.snareFlux = h3
        frame.midHarmony = h2; frame.dropBloom = h1; frame.clapOnset = h3
        frame.cinemaLFE = h1; frame.cinemaImpact = h2; frame.cinemaDialogMask = h3
        frame.vocalEnergy = h1; frame.syllableOnset = h2; frame.consonantEnergy = h3
        frame.isVoiced = (i % 2 == 0)
        frame.vocalPitchHz = d1; frame.f1Hz = d2; frame.f2Hz = d1
        frame.bassCentroidHz = d1; frame.melodic808Hz = d2; frame.beatBPM = d1
        frame.riserTension = h1; frame.climaxLift = h2; frame.vibratoWave = h3
        frame.measuredDt = h2

        let preset = presets[i % presets.count]
        let useStudio = (i % 11 == 0)
        let rig: StudioPresetConfig? = useStudio ? rigs[i % rigs.count] : nil
        let intensity = hostileF[Int(rng.next() % UInt64(hostileF.count))]

        if let act = vibe.computeTickForTesting(
            frame: frame,
            preset: preset,
            userIntensity: intensity,
            dt: h1,
            velvetFadeInGain: h3,
            studioPreset: rig
        ) {
            if !verifyActuationInvariants(act, preset: preset, isStudio: useStudio) {
                safetyViolations += 1
            }
        }

        let mode = modes[i % modes.count]
        let ceil = max(0, min(1, rng.unit()))
        let out = light.evaluateAudioTickForTesting(
            frame: frame,
            mode: mode,
            ceiling: ceil,
            keepSoftBaseGlow: (i % 2 == 0),
            dt: h1,
            velvetFadeInGain: h2,
            studioPreset: rig,
            nowOverride: Double(i) * 0.010
        )
        if !out.brightness.isFinite || out.brightness < -1e-5 || out.brightness > 1.0 + 1e-5 {
            lightViolations += 1
        }
    }

    check(safetyViolations == 0, "Zero VibeEngine hardware safety violations across \(iterations) chaos frames (got \(safetyViolations))")
    check(lightViolations == 0, "Zero VibeLightEngine brightness violations across \(iterations) chaos frames (got \(lightViolations))")
}

// MARK: - 2. Per-Preset Calibration & Pairwise Separation Gate (Section 3.6)

private func testPresetCalibrationSeparation() {
    print("-> [2/5] Per-Preset Calibration & Pairwise Separation (6 Feel + 6 Light + Draw 2.0 + Studio)...")

    // --- Trackpad Feel Presets ---
    // A. Bass Only vs Rhythm + Bass on pure snare vs heavy kick
    let snareFrame: TactileFrame = {
        var f = TactileFrame(); f.isSilent = false
        f.rhythmEnergy = 0.85; f.rhythmOnset = 0.90; f.snareFlux = 0.88
        f.subBass = 0.02; f.kickEnergy = 0.02; f.kickOnset = 0.0
        return f
    }()
    let kickFrame: TactileFrame = {
        var f = TactileFrame(); f.isSilent = false
        f.subBass = 0.88; f.kickEnergy = 0.92; f.kickOnset = 0.90
        f.melodic808Hz = 66.0; f.dropBloom = 0.60
        return f
    }()

    let vBass = VibeEngine(skipHardwareInit: true); vBass.configureMockHardwareForTesting()
    let vRhythm = VibeEngine(skipHardwareInit: true); vRhythm.configureMockHardwareForTesting()
    let bassOnSnare = vBass.computeTickForTesting(frame: snareFrame, preset: .bassOnly, userIntensity: 0.9)
    let rhythmOnSnare = vRhythm.computeTickForTesting(frame: snareFrame, preset: .rhythmBass, userIntensity: 0.9)
    check((bassOnSnare?.level ?? 0) < 0.05, "Bass Only ignores pure snare clutter (got \(bassOnSnare?.level ?? 0))")
    check((rhythmOnSnare?.level ?? 0) > 0.45 && (rhythmOnSnare?.tones[0].hz ?? 0) >= 170.0, "Rhythm+Bass snaps hard on snare >= 170 Hz (got \(String(describing: rhythmOnSnare)))")

    let vBass2 = VibeEngine(skipHardwareInit: true); vBass2.configureMockHardwareForTesting()
    let bassOnKick = vBass2.computeTickForTesting(frame: kickFrame, preset: .bassOnly, userIntensity: 1.0)
    check((bassOnKick?.level ?? 0) > 0.60 && (bassOnKick?.tones[0].hz ?? 999) <= 140.0, "Bass Only hits hard <= 140 Hz on heavy kick (got \(String(describing: bassOnKick)))")

    // B. Cinema: calm on pure dialog (< 0.03), Two-Stage Explosion (#34) on impact
    let dialogFrame: TactileFrame = {
        var f = TactileFrame(); f.isSilent = false
        f.cinemaLFE = 0.0; f.cinemaImpact = 0.0; f.cinemaDialogMask = 0.0
        f.vocalEnergy = 0.85; f.isVoiced = true
        return f
    }()
    let explosionFrame: TactileFrame = {
        var f = TactileFrame(); f.isSilent = false
        f.cinemaLFE = 0.85; f.cinemaImpact = 0.92; f.cinemaDialogMask = 1.0
        return f
    }()
    let vCin = VibeEngine(skipHardwareInit: true); vCin.configureMockHardwareForTesting()
    let cinDialog = vCin.computeTickForTesting(frame: dialogFrame, preset: .cinema, userIntensity: 1.0)
    check((cinDialog?.level ?? 0) < 0.03, "Cinema pure dialog stays < 0.03 (got \(cinDialog?.level ?? 0))")
    let cinStage1 = vCin.computeTickForTesting(frame: explosionFrame, preset: .cinema, userIntensity: 1.0)
    var quietAfterBoom = TactileFrame(); quietAfterBoom.isSilent = false; quietAfterBoom.cinemaDialogMask = 1.0
    var cinStage2: SanitizedActuation?
    for _ in 0..<5 {
        cinStage2 = vCin.computeTickForTesting(frame: quietAfterBoom, preset: .cinema, userIntensity: 1.0)
    }
    check((cinStage1?.tones[0].hz ?? 0) >= 150.0, "Cinema #34 Stage 1 supersonic crack >= 150 Hz (got \(String(describing: cinStage1?.tones[0].hz)))")
    check((cinStage2?.tones[0].hz ?? 999) <= 68.0 && (cinStage2?.level ?? 0) > 0.10, "Cinema #34 Stage 2 rolling ~62 Hz tectonic wave (got \(String(describing: cinStage2)))")

    // C. Lyrics <= 0.48 cap & drums filtered out
    let vocalFrame: TactileFrame = {
        var f = TactileFrame(); f.isSilent = false
        f.vocalEnergy = 0.95; f.syllableOnset = 0.80; f.isVoiced = true
        f.vocalPitchHz = 220; f.f1Hz = 650; f.f2Hz = 1650; f.f1Amp = 0.5; f.f2Amp = 0.5
        return f
    }()
    let vLyr = VibeEngine(skipHardwareInit: true); vLyr.configureMockHardwareForTesting()
    var lyrOut: SanitizedActuation?
    for _ in 0..<5 { lyrOut = vLyr.computeTickForTesting(frame: vocalFrame, preset: .lyrics, userIntensity: 1.0) }
    check((lyrOut?.level ?? 0) > 0.15 && (lyrOut?.level ?? 1) <= 0.48, "Lyrics active and strictly <= 0.48 (got \(String(describing: lyrOut?.level)))")

    // D. Full Song VE-6: chorus vocal + snare retains groove snap
    let chorusFrame: TactileFrame = {
        var f = vocalFrame
        f.rhythmEnergy = 0.82; f.rhythmOnset = 0.86; f.snareFlux = 0.80
        return f
    }()
    let vFull = VibeEngine(skipHardwareInit: true); vFull.configureMockHardwareForTesting()
    var fullOut: SanitizedActuation?
    for _ in 0..<5 { fullOut = vFull.computeTickForTesting(frame: chorusFrame, preset: .fullSong, userIntensity: 1.0) }
    check((fullOut?.level ?? 0) > 0.35 && (fullOut?.tones[0].hz ?? 0) >= 170.0, "Full Song VE-6 retains snare groove snap during vocals (got \(String(describing: fullOut)))")

    // E. Subtle <= 0.52 & softer than Bass Only
    let vSub = VibeEngine(skipHardwareInit: true); vSub.configureMockHardwareForTesting()
    let subOut = vSub.computeTickForTesting(frame: kickFrame, preset: .subtle, userIntensity: 1.0)
    check((subOut?.level ?? 1) <= 0.52 && (subOut?.level ?? 1) < (bassOnKick?.level ?? 0) && (subOut?.tones.count ?? 0) == 1, "Subtle <= 0.52, single soft tone, gentler than Bass Only (got \(String(describing: subOut)))")

    // --- Keyboard Lighting Modes ---
    let lCin = VibeLightEngine(skipHardwareProbe: true); lCin.configureMockHardwareForTesting(initialBrightness: 1.0)
    var cinLightDialog: Float = 1.0
    for i in 0..<30 {
        cinLightDialog = lCin.evaluateAudioTickForTesting(frame: dialogFrame, mode: .cinemaGlow, ceiling: 1.0, keepSoftBaseGlow: false, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: Double(i) * 0.010).brightness
    }
    let cinLightBoom = lCin.evaluateAudioTickForTesting(frame: explosionFrame, mode: .cinemaGlow, ceiling: 1.0, keepSoftBaseGlow: false, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 0.40).brightness
    check(cinLightDialog < 0.12 && cinLightBoom > 0.75, "Cinema Glow calm on dialog (\(cinLightDialog)) vs bright on impact (\(cinLightBoom))")

    let lVoc = VibeLightEngine(skipHardwareProbe: true); lVoc.configureMockHardwareForTesting(initialBrightness: 1.0)
    var vPos = vocalFrame; vPos.vibratoWave = 1.0
    var vNeg = vocalFrame; vNeg.vibratoWave = -1.0
    for i in 0..<20 {
        _ = lVoc.evaluateAudioTickForTesting(frame: vocalFrame, mode: .vocalGlow, ceiling: 1.0, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: Double(i) * 0.010)
    }
    let bPos = lVoc.evaluateAudioTickForTesting(frame: vPos, mode: .vocalGlow, ceiling: 1.0, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 0.25).brightness
    let bNeg = lVoc.evaluateAudioTickForTesting(frame: vNeg, mode: .vocalGlow, ceiling: 1.0, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 0.26).brightness
    check(bPos > bNeg, "Vocal Glow #36 vibrato shimmer brightens positive crest (\(bPos) > \(bNeg))")

    let cbMin = VibeLightEngine.calmBreathValue(elapsedSeconds: 0.0, ceiling: 0.8, keepSoftBaseGlow: true)
    let cbMax = VibeLightEngine.calmBreathValue(elapsedSeconds: 2.8, ceiling: 0.8, keepSoftBaseGlow: true)
    check(cbMin < 0.25 && abs(cbMax - 0.8) < 0.01, "Calm Breath 5.6 s cosine sweeps [floor, ceiling] (\(cbMin) -> \(cbMax))")

    // --- Draw 2.0 & Studio Config ---
    check(DrawTexture.fromStored("strings") == .drumPads, "DrawTexture migrates V4 strings -> drumPads")
    let p0 = VibeEngine.drumPadSpec(x: 0.2, y: 0.2)
    let p1 = VibeEngine.drumPadSpec(x: 0.8, y: 0.2)
    let p2 = VibeEngine.drumPadSpec(x: 0.2, y: 0.8)
    let p3 = VibeEngine.drumPadSpec(x: 0.8, y: 0.8)
    check(p0.padIndex == 0 && p1.padIndex == 1 && p2.padIndex == 2 && p3.padIndex == 3, "All 4 Drum Pad quadrants distinct")
    check(Set([p0.tones[0].hz, p1.tones[0].hz, p2.tones[0].hz, p3.tones[0].hz]).count == 4, "All 4 Drum Pad frequencies unique")

    let hostileJSON = Data(#"{"schemaVersion":5,"name":"  \u0000EvilRig  ","subWeight":999,"snapWeight":-5,"vocalWeight":0.5,"dropBoost":5,"pitchBiasHz":9999,"lightFloor":-2,"lightContrastGamma":99}"#.utf8)
    let decoded = try? JSONDecoder().decode(StudioPresetConfig.self, from: hostileJSON)
    check(decoded != nil && decoded!.subWeight == 1.0 && decoded!.snapWeight == 0.0 && decoded!.pitchBiasHz == 200.0 && decoded!.lightContrastGamma == 2.2, "Hostile StudioPresetConfig JSON clamped safely")
}

// MARK: - 3. XPC Coalescing (Section 3.0.B #3) + VL-2 / VL-3 / VL-4 Fixes

private func testLightEngineFixesAndCoalescing() {
    print("-> [3/5] XPC Coalescing (>= 50% reduction, 0-tick transient) + VL-2 / VL-3 / VL-4...")
    let light = VibeLightEngine(skipHardwareProbe: true)
    light.configureMockHardwareForTesting(initialBrightness: 1.0)

    // 200 ticks (2.0 s) of gentle Music Glow swell -> verify >= 50% XPC write reduction
    var swellWrites = 0
    for i in 0..<200 {
        var f = TactileFrame(); f.isSilent = false
        let wave = Float(0.35 + 0.30 * sin(Double(i) * 0.06))
        f.subBass = wave; f.midHarmony = wave * 0.8
        let res = light.evaluateAudioTickForTesting(frame: f, mode: .musicGlow, ceiling: 1.0, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: Double(i) * 0.010)
        if res.xpcWritten { swellWrites += 1 }
    }
    print("   Slow swell XPC writes: \(swellWrites) / 200 ticks (\(100 - swellWrites / 2)% reduction)")
    check(swellWrites <= 100, "Hardware-interpolated XPC coalescing cuts slow-swell wakeups by >= 50% (got \(swellWrites)/200)")

    // Immediate 0-tick beat transient bypass (#99) right 10 ms after a write
    var beatFrame = TactileFrame(); beatFrame.isSilent = false
    beatFrame.kickOnset = 0.95; beatFrame.dropBloom = 0.85; beatFrame.subBass = 0.90
    let beatRes = light.evaluateAudioTickForTesting(frame: beatFrame, mode: .beatPulse, ceiling: 1.0, keepSoftBaseGlow: false, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 2.010)
    check(beatRes.isTransient && beatRes.xpcWritten, "Zero-lag transient bypass fires immediately on beat hit")

    // VL-3: Fine-step Option+Shift+F5/F6 (+0.0156) within 80 ms of self-write must NOT be swallowed!
    light.setConjoinedBrightness(0.50, holdPreviewFor: 0)
    light.simulateExternalHardwareBrightnessForTesting(0.5156)
    check(abs(light.conjoinedBrightness - 0.5156) < 0.001, "VL-3 fine-step 1/64 (0.0156) external key step preserved (got \(light.conjoinedBrightness))")

    // VL-2: Stale audio-tick ceiling must NOT overwrite fresh external change!
    var dummy = TactileFrame(); dummy.isSilent = false; dummy.subBass = 0.5
    light.processAudioTick(frame: dummy, mode: .musicGlow, ceiling: 0.50, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, ceilingRevision: 0)
    check(abs(light.conjoinedBrightness - 0.5156) < 0.001, "VL-2 external brightness protected against stale audio-tick ceiling (got \(light.conjoinedBrightness))")

    // VL-4: Entering silence from dim beat state must glide UPWARD to ceiling (never dip darker!)
    let lPause = VibeLightEngine(skipHardwareProbe: true)
    lPause.configureMockHardwareForTesting(initialBrightness: 0.80)
    var quietBeat = TactileFrame(); quietBeat.isSilent = false; quietBeat.subBass = 0.15
    for i in 0..<25 {
        _ = lPause.evaluateAudioTickForTesting(frame: quietBeat, mode: .beatPulse, ceiling: 0.80, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: Double(i) * 0.010)
    }
    let prePause = lPause.liveTelemetry.level
    var minDuringPause = prePause
    var silentF = TactileFrame(); silentF.isSilent = true
    for i in 0..<60 {
        let b = lPause.evaluateAudioTickForTesting(frame: silentF, mode: .beatPulse, ceiling: 0.80, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 0.30 + Double(i) * 0.010).brightness
        if b < minDuringPause { minDuringPause = b }
    }
    check(minDuringPause >= prePause - 0.01 && lPause.liveTelemetry.level > 0.72, "VL-4 pause glides upward without dipping darker (pre=\(prePause), min=\(minDuringPause), end=\(lPause.liveTelemetry.level))")
}

// MARK: - 4. 50,000-Tick Microsecond CPU & Zero-Leak RAM Soak (Tier 5)

private func test50kPerfAndMemorySoak() {
    #if TSAN
    print("-> [4/5] Skipping strict wall-time/RSS gate under TSan instrumentation...")
    #else
    print("-> [4/5] 50,000-Tick Dual-Engine CPU (< 0.08 ms/tick) & Flat RSS (<= 24 MB) Soak...")
    let vibe = VibeEngine(skipHardwareInit: true)
    vibe.configureMockHardwareForTesting()
    let light = VibeLightEngine(skipHardwareProbe: true)
    light.configureMockHardwareForTesting(initialBrightness: 0.85)

    var frame = TactileFrame()
    frame.isSilent = false
    frame.subBass = 0.65; frame.kickEnergy = 0.72; frame.rhythmEnergy = 0.48
    frame.midHarmony = 0.55; frame.melodic808Hz = 74.0; frame.beatBPM = 124.0; frame.beatConfidence = 0.88

    // Warmup
    for i in 0..<500 {
        frame.kickOnset = (i % 48 == 0) ? 0.85 : 0.0
        vibe.processTick(frame: frame, preset: .rhythmBass, userIntensity: 0.85, dt: 0.010, velvetFadeInGain: 1.0)
        light.processAudioTick(frame: frame, mode: .musicGlow, ceiling: 0.85, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0)
    }

    let rssBefore = currentRSSMB()
    let t0 = CACurrentMediaTime()
    for i in 0..<50_000 {
        frame.kickOnset = (i % 48 == 0) ? 0.88 : 0.0
        frame.rhythmOnset = (i % 48 == 24) ? 0.78 : 0.0
        frame.dropBloom = (i % 500 == 0) ? 0.82 : 0.0
        vibe.processTick(frame: frame, preset: .rhythmBass, userIntensity: 0.85, dt: 0.010, velvetFadeInGain: 1.0)
        light.processAudioTick(frame: frame, mode: .musicGlow, ceiling: 0.85, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0)
    }
    let elapsedMs = (CACurrentMediaTime() - t0) * 1000.0
    let perTickMs = elapsedMs / 50_000.0
    let rssAfter = currentRSSMB()
    let rssDelta = rssAfter - rssBefore

    print(String(format: "   50,000 ticks: %.4f ms/tick | RSS: %.2f MB -> %.2f MB (delta %+.2f MB)", perTickMs, rssBefore, rssAfter, rssDelta))
    check(perTickMs < 0.08, "Average dual-engine tick < 0.08 ms (got \(perTickMs) ms)")
    check(rssAfter <= 24.0, "Resident memory <= 24 MB (got \(rssAfter) MB)")
    check(rssDelta < 3.0, "Zero memory leak across 50,000 actuations (RSS delta \(rssDelta) MB)")
    #endif
}

// MARK: - 5. 8-Thread Concurrency Torture & Sleep/Wake Race Harness (Tier 4 + TSan)

private final class SleepWriteGuard: @unchecked Sendable {
    private let lock = NSLock()
    var asleep = false
    var sleepWrites = 0

    func setAsleep(_ v: Bool) {
        lock.lock(); asleep = v; lock.unlock()
    }
    func recordWrite() {
        lock.lock()
        if asleep { sleepWrites += 1 }
        lock.unlock()
    }
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return sleepWrites
    }
}

private func test8ThreadConcurrencyTorture() {
    print("-> [5/5] 8-Thread Concurrency Torture & Sleep/Wake Race Harness...")
    let vibe = VibeEngine(skipHardwareInit: true)
    vibe.configureMockHardwareForTesting()
    let light = VibeLightEngine(skipHardwareProbe: true)
    light.configureMockHardwareForTesting(initialBrightness: 0.80)
    let guardTracker = SleepWriteGuard()

    light.onMockHardwareWrite = { _, _, _ in
        guardTracker.recordWrite()
    }

    let group = DispatchGroup()
    let queues = (0..<8).map { DispatchQueue(label: "com.vibepad.torture.\($0)", qos: .userInteractive) }

    // Threads 0-1: 100 Hz VibeEngine + VibeLightEngine audio ticks
    for tIdx in 0..<2 {
        group.enter()
        queues[tIdx].async {
            var f = TactileFrame(); f.isSilent = false
            f.subBass = 0.7; f.kickOnset = 0.8; f.vocalEnergy = 0.5; f.isVoiced = true
            let presets = FeelPreset.allCases
            let modes = KeyboardLightMode.allCases
            for i in 0..<1500 {
                f.isSilent = (i % 40 == 0)
                vibe.processTick(frame: f, preset: presets[i % presets.count], userIntensity: 0.8, dt: 0.010, velvetFadeInGain: 1.0)
                light.processAudioTick(frame: f, mode: modes[i % modes.count], ceiling: 0.8, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0)
            }
            group.leave()
        }
    }

    // Thread 2: Sleep / Wake transitions (strictly asserting 0 writes during sleep)
    group.enter()
    queues[2].async {
        for _ in 0..<80 {
            light.handleSystemOrDisplaySleep()
            guardTracker.setAsleep(true)
            // Verify explicitly that ticks & pulses while asleep do zero writes
            var f = TactileFrame(); f.isSilent = false; f.kickOnset = 0.95; f.dropBloom = 0.95
            light.processAudioTick(frame: f, mode: .beatPulse, ceiling: 0.9, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0)
            light.triggerInteractivePulse(intensity: 1.0, decayMs: 100)
            light.setConjoinedBrightness(0.9)
            guardTracker.setAsleep(false)
            light.handleSystemOrDisplayWake()
            light.beginOwnershipIfNeeded()
        }
        group.leave()
    }

    // Thread 3: External F5/F6 brightness notifications
    group.enter()
    queues[3].async {
        for i in 0..<1000 {
            light.simulateExternalHardwareBrightnessForTesting(Float(i % 16) / 16.0)
        }
        group.leave()
    }

    // Thread 4: Calm Breath start/stop & interactive pulses
    group.enter()
    queues[4].async {
        for i in 0..<60 {
            if i % 2 == 0 {
                light.startCalmBreathLoop(ceiling: 0.75, keepSoftBaseGlow: true)
            } else {
                light.stopCalmBreathLoop()
                light.triggerInteractivePulse(intensity: 0.7, decayMs: 90)
            }
        }
        light.stopCalmBreathLoop()
        group.leave()
    }

    // Thread 5: Rapid Draw Mode 2.0 start/stop + texture switching
    group.enter()
    queues[5].async {
        let textures = DrawTexture.allCases
        for i in 0..<80 {
            vibe.startDrawMode(intensity: 0.8, texture: textures[i % textures.count])
            vibe.setDrawTexture(textures[(i + 1) % textures.count])
            vibe.stopDrawMode()
        }
        group.leave()
    }

    // Thread 6: Rapid MacHaptics bursts across all 18 kinds
    group.enter()
    queues[6].async {
        let kinds: [MacHapticKind] = [
            .spaceSwipe, .scrollDetent(velocity: 0.8), .screenEdgeBump(velocity: 0.7),
            .volumeStep(up: true, level: 1.0), .brightnessStep(up: false, level: 0.0),
            .muteToggle(muted: false), .appSwitch, .sliderPreview, .sliderDetent(atEndStop: true),
            .powerAdapterChanged(pluggedIn: true), .lowBatteryWarning(percent: 10),
            .trackChanged, .playPauseToggled(playing: true), .audioRouteConnected,
            .displayTopologyChanged, .volumeMounted(mounted: true),
            .themeAppearanceFlipped, .wakeGreeting
        ]
        for i in 0..<250 {
            vibe.playMacHaptic(kinds[i % kinds.count], intensity: 0.8)
        }
        group.leave()
    }

    // Thread 7: Telemetry & thermal guard concurrent reads/writes
    group.enter()
    queues[7].async {
        for i in 0..<1500 {
            vibe.setThermalCritical(i % 2 == 0)
            _ = vibe.liveTelemetry
            _ = light.liveTelemetry
            _ = light.conjoinedBrightness
        }
        group.leave()
    }

    let waitResult = group.wait(timeout: .now() + .seconds(25))
    check(waitResult == .success, "8-thread torture completed without deadlock")
    check(guardTracker.count == 0, "Zero CoreBrightness XPC writes leaked during sleep (got \(guardTracker.count))")
}

// MARK: - 6. Beat Punch, Zero Dead-Zone Curve, Transient Latency & VL-2 Slider Recovery Regression

private func testBeatFeelAndLatencyRegressions() {
    print("-> [6/6] Beat Punch, Zero Dead-Zone Intensity Curve, Transient Latency & VL-2 Recovery...")

    // A. Monotonic intensity sweep (zero dead zones from 15% to 100%)
    let sweepPoints: [Float] = [0.15, 0.35, 0.55, 0.75, 1.00]
    var sweepLevels: [Float] = []
    var kickF = TactileFrame(); kickF.isSilent = false
    kickF.subBass = 0.85; kickF.kickEnergy = 0.92; kickF.kickOnset = 0.90; kickF.melodic808Hz = 65.0
    for u in sweepPoints {
        let v = VibeEngine(skipHardwareInit: true)
        v.configureMockHardwareForTesting()
        let act = v.computeTickForTesting(frame: kickF, preset: .bassOnly, userIntensity: u, dt: 0.010, velvetFadeInGain: 1.0)
        sweepLevels.append(act?.level ?? 0)
    }
    check(sweepLevels[0] >= 0.14, "15% intensity has zero dead zone on kick (got \(sweepLevels[0]))")
    var monotonic = true
    for i in 1..<sweepLevels.count {
        if sweepLevels[i] <= sweepLevels[i - 1] { monotonic = false }
    }
    check(monotonic && sweepLevels.last! >= 0.80 && sweepLevels.last! <= kVibeHardMaxLevel, "Intensity curve strictly monotonic 15%->100% up to >= 0.80 (levels=\(sweepLevels))")

    // B. Stage-0 kick punch (0-tick latency, full >= 16.5 ms impulse, deep <= 140 Hz in Bass Only)
    let vPunch = VibeEngine(skipHardwareInit: true)
    vPunch.configureMockHardwareForTesting()
    let stage0 = vPunch.computeTickForTesting(frame: kickF, preset: .bassOnly, userIntensity: 1.0, dt: 0.010, velvetFadeInGain: 1.0)
    check(stage0 != nil && stage0!.level >= 0.78 && stage0!.durationMs >= 16.5 && stage0!.tones[0].hz <= 140.0,
          "Stage-0 kick delivers immediate 0-tick punch >= 0.78 & >= 16.5 ms (got \(String(describing: stage0)))")

    // C. Music Glow & Beat Pulse fire immediate 0-tick transient bypass on every beat (not just downbeats)
    let lBeat = VibeLightEngine(skipHardwareProbe: true)
    lBeat.configureMockHardwareForTesting(initialBrightness: 0.85)
    var minB: Float = 1.0
    var maxB: Float = 0.0
    var transientBypasses = 0
    for tick in 0..<120 {
        let phase = tick % 50
        var f = TactileFrame(); f.isSilent = false
        f.subBass = phase < 12 ? 0.80 : 0.12
        f.kickOnset = (phase == 0) ? 0.90 : 0.0
        f.isDownbeat = false // explicitly non-downbeat beat!
        let r = lBeat.evaluateAudioTickForTesting(frame: f, mode: .beatPulse, ceiling: 0.85, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: Double(tick) * 0.010)
        if tick >= 20 {
            minB = min(minB, r.brightness)
            maxB = max(maxB, r.brightness)
        }
        if phase == 0 && r.isTransient && r.xpcWritten { transientBypasses += 1 }
    }
    check(transientBypasses >= 2, "Non-downbeat kicks still trigger 0-tick transient XPC bypass (got \(transientBypasses))")
    check((maxB - minB) >= 0.45, "Beat Pulse retains full optical contrast swing >= 0.45 (min=\(minB), max=\(maxB))")

    // D. VL-2 slider drag immediately recovers after external ALS / F5-F6 notification
    let lSync = VibeLightEngine(skipHardwareProbe: true)
    lSync.configureMockHardwareForTesting(initialBrightness: 0.50)
    lSync.simulateExternalHardwareBrightnessForTesting(0.62)
    lSync.setConjoinedBrightness(0.90, holdPreviewFor: 0)
    var steadyF = TactileFrame(); steadyF.isSilent = false; steadyF.subBass = 0.45
    lSync.processAudioTick(frame: steadyF, mode: .musicGlow, ceiling: 0.90, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, ceilingRevision: 1)
    check(abs(lSync.conjoinedBrightness - 0.90) < 0.005, "VL-2 explicit slider drag overrides prior ALS notification immediately (got \(lSync.conjoinedBrightness))")
}

// MARK: - 7. V4 Smoothness, Critical Damping, Isolated Drum Pad Chains & Concentric Ripple Waves

private func testSmoothnessCriticalDampingAndDrawVoices() {
    print("-> [7/7] Critical Damping (Zero Tail Buzz), Smooth 808 Glide, Isolated Drum Pads & Ripple Waves...")

    // A. Critical Damping: after a hard kick, inter-beat quiet gap settles cleanly to 0 (zero tail buzz!)
    var hardKick = TactileFrame(); hardKick.isSilent = false
    hardKick.subBass = 0.88; hardKick.kickEnergy = 0.92; hardKick.kickOnset = 0.92; hardKick.melodic808Hz = 65.0
    var quietGap = TactileFrame(); quietGap.isSilent = false
    quietGap.subBass = 0.01; quietGap.kickEnergy = 0.01; quietGap.rhythmEnergy = 0.01

    for preset in [FeelPreset.bassOnly, .rhythmBass, .fullSong, .subtle] {
        let eng = VibeEngine(skipHardwareInit: true)
        eng.configureMockHardwareForTesting()
        let hit = eng.computeTickForTesting(frame: hardKick, preset: preset, userIntensity: 0.85, dt: 0.010, velvetFadeInGain: 1.0)
        var tailAfter160ms: Float = 0
        for tick in 0..<20 {
            let out = eng.computeTickForTesting(frame: quietGap, preset: preset, userIntensity: 0.85, dt: 0.010, velvetFadeInGain: 1.0)
            if tick >= 16 {
                tailAfter160ms = max(tailAfter160ms, out?.level ?? 0)
            }
        }
        check((hit?.level ?? 0) > 0.15 && tailAfter160ms < 0.03,
              "\(preset.title) critically damped with zero tail buzz after 160 ms (hit=\(hit?.level ?? 0), tail=\(tailAfter160ms))")
    }

    // B. Smooth 808 Pitch Tracking (no abrupt FM jitter across sustained 808 glide)
    let eng808 = VibeEngine(skipHardwareInit: true)
    eng808.configureMockHardwareForTesting()
    var prevHz: Double? = nil
    var maxStepHz: Double = 0
    var maxSustainedLvl: Float = 0
    for tick in 0..<40 {
        var f = TactileFrame(); f.isSilent = false
        f.subBass = 0.72; f.kickEnergy = 0.12
        f.bassCentroidHz = 68.0
        f.melodic808Hz = 66.0 + Double(tick) * 0.4 // Smooth 66 -> 82 Hz glide
        if let act = eng808.computeTickForTesting(frame: f, preset: .bassOnly, userIntensity: 0.85, dt: 0.010, velvetFadeInGain: 1.0) {
            if let p = prevHz { maxStepHz = max(maxStepHz, abs(act.tones[0].hz - p)) }
            prevHz = act.tones[0].hz
            maxSustainedLvl = max(maxSustainedLvl, act.level)
        }
    }
    check(maxStepHz < 3.5 && maxSustainedLvl < 0.85,
          "Sustained 808 glide is silky smooth with zero FM jitter or pinning (maxStep=\(maxStepHz) Hz, maxLvl=\(maxSustainedLvl))")

    // C. Isolated Drum Pads 808 Kick & Snare Voice Chains
    let kickChain = VibeEngine.drumPadVoiceChain(forPadIndex: 0)
    let snareChain = VibeEngine.drumPadVoiceChain(forPadIndex: 1)
    let tomChain = VibeEngine.drumPadVoiceChain(forPadIndex: 2)
    let hatChain = VibeEngine.drumPadVoiceChain(forPadIndex: 3)
    check(kickChain.count == 2 && kickChain[0].delayMs == 0 && kickChain[1].delayMs == 15 && kickChain[1].tones[0].hz <= 68.0,
          "Drum Pads Pad 0 has isolated 2-stage 808 Kick beater -> 64 Hz sub chain")
    check(snareChain.count == 2 && snareChain[0].delayMs == 0 && snareChain[1].delayMs == 12 && snareChain[0].tones[0].hz >= 180.0,
          "Drum Pads Pad 1 has isolated 2-stage Snare crack -> wire decay chain")
    check(tomChain.count == 1 && hatChain.count == 1 && hatChain[0].durationMs <= 8.0,
          "Drum Pads Pads 2 & 3 have crisp isolated Tom and Hi-Hat voices")

    // D. Smooth Concentric Critically Damped Ripple Waves (5 expanding rings then dead silent)
    var rings: [(delayMs: Int, hz: Double, subHz: Double, durationMs: Double, strength: Float)] = []
    for k in 0..<5 {
        if let spec = VibeEngine.rippleRingSpec(ringIndex: k, originHz: 156.0, baseStrength: 0.88) {
            rings.append(spec)
        }
    }
    let ring5 = VibeEngine.rippleRingSpec(ringIndex: 5, originHz: 156.0, baseStrength: 0.88)
    var expandingIntervals = true
    var decayingStrength = true
    var coolingFreq = true
    for i in 1..<rings.count {
        if rings[i].strength >= rings[i - 1].strength { decayingStrength = false }
        if rings[i].hz > rings[i - 1].hz { coolingFreq = false }
        if i >= 2 {
            let prevGap = rings[i - 1].delayMs - rings[i - 2].delayMs
            let curGap = rings[i].delayMs - rings[i - 1].delayMs
            if curGap <= prevGap { expandingIntervals = false }
        }
    }
    check(rings.count == 5 && ring5 == nil && expandingIntervals && decayingStrength && coolingFreq,
          "Concentric Ripple waves expand smoothly across 5 critically damped rings then terminate silently")

    // E. Silky Music Glow (zero jarring normal-kick snap) vs Snappy Beat Pulse (instant 0-tick beat snap)
    let lMusic = VibeLightEngine(skipHardwareProbe: true)
    lMusic.configureMockHardwareForTesting(initialBrightness: 0.85)
    var normalKick = TactileFrame(); normalKick.isSilent = false
    normalKick.subBass = 0.78; normalKick.kickOnset = 0.85; normalKick.dropBloom = 0.0
    let mgKick = lMusic.evaluateAudioTickForTesting(frame: normalKick, mode: .musicGlow, ceiling: 0.85, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 0.10)
    var dropKick = normalKick; dropKick.dropBloom = 0.85
    let mgDrop = lMusic.evaluateAudioTickForTesting(frame: dropKick, mode: .musicGlow, ceiling: 0.85, keepSoftBaseGlow: true, dt: 0.010, velvetFadeInGain: 1.0, nowOverride: 0.20)
    check(!mgKick.isTransient && mgDrop.isTransient,
          "Music Glow stays silky-fluid on normal kicks (no jitter) while flashing instantly on Drop-Bloom")
}

// MARK: - Entry Point

@main
struct Phase2EngineTestsMain {
    static func main() {
        print("=== VibePAD V5 — STOP GATE 2 ENGINE SAFETY, CALIBRATION & TSan VERIFICATION ===")
        test100kSafetyFuzz()
        testPresetCalibrationSeparation()
        testLightEngineFixesAndCoalescing()
        test50kPerfAndMemorySoak()
        test8ThreadConcurrencyTorture()
        testBeatFeelAndLatencyRegressions()
        testSmoothnessCriticalDampingAndDrawVoices()

        print("=== SUMMARY: \(Gate2Counter.shared.passed) passed, \(Gate2Counter.shared.failed) failed ===")
        if Gate2Counter.shared.failed > 0 { exit(1) }
    }
}
