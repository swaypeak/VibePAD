// Tests/Phase1DSPTests.swift
// VibePAD V5 — Stop Gate 1 Comprehensive DSP, TinyML, VibeLink, Monitor & 100k Chaos Test Suite

import CoreAudio
import Foundation

// MARK: - Minimal Test Runner

private final class TestCounter: @unchecked Sendable {
    static let shared = TestCounter()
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
    TestCounter.shared.record(condition(), message)
}

private struct TestRNG {
    var s: UInt64
    init(_ seed: UInt64) { s = seed == 0 ? 0xCAFEBABE12345678 : seed }
    mutating func next() -> UInt64 {
        s ^= s >> 12; s ^= s << 25; s ^= s >> 27
        return s &* 2685821657736338717
    }
    mutating func uniform(_ lo: Double = 0, _ hi: Double = 1) -> Double {
        lo + (hi - lo) * Double(next() >> 11) * (1.0 / Double(1 << 53))
    }
}

private func isFrameFinite(_ f: TactileFrame) -> Bool {
    let floats: [Float] = [
        f.subBass, f.kickEnergy, f.kickAvg, f.rhythmEnergy, f.midHarmony,
        f.kickOnset, f.rhythmOnset, f.dropBloom, f.clapOnset, f.cinemaLFE,
        f.cinemaImpact, f.cinemaDialogMask, f.vocalEnergy, f.syllableOnset,
        f.vocalTonality, f.consonantEnergy, f.f1Amp, f.f2Amp, f.f3Amp,
        f.ringtoneEnergy, f.ringtoneCentroidNorm, f.ringtoneOnset,
        f.beatPhase, f.beatConfidence, f.onsetDensity, f.swingRatio,
        f.countdownPulse, f.riserTension, f.tapeStopDive, f.climaxLift,
        f.cymbalSatinTail, f.thinBassRestoration, f.subBassTightness,
        f.hiHatShimmer, f.stereoWidth, f.harmonicWarmth, f.vibratoWave,
        f.clapBrightness, f.snareFlux, f.guitarCrunch, f.orchestralSwell,
        f.pluckOnset, f.brickwallFlux, f.ambientDrift, f.beatboxSnap,
        f.measuredDt,
        f.scene.dropWeight, f.scene.grooveWeight, f.scene.vocalFocusWeight,
        f.scene.cinemaActionWeight, f.scene.dialogueCalmWeight, f.scene.balladWeight,
        f.scene.climaxLift, f.scene.rockMetalWeight, f.scene.orchestralWeight, f.scene.ambientWeight
    ]
    for v in floats where !v.isFinite { return false }
    let doubles: [Double] = [
        f.bassCentroidHz, f.vocalPitchHz, f.consonantHz, f.f1Hz, f.f2Hz, f.f3Hz,
        f.beatBPM, f.melodic808Hz, f.logDrumGlideHz, f.roomInstrumentHz, f.sampleRateHz
    ]
    for v in doubles where !v.isFinite { return false }
    return true
}

// MARK: - 1. Multi-Sample-Rate Parity (AA-1: 44.1 / 48 / 96 kHz)

private func testMultiSampleRateParity() {
    print("-> [1/8] Multi-Sample-Rate Parity (44.1 / 48 / 96 kHz)...")
    let rates: [Double] = [44_100, 48_000, 96_000]
    var subVals: [Float] = []
    var f0Vals: [Double] = []
    var f1Vals: [Double] = []
    var f2Vals: [Double] = []

    for sr in rates {
        let analyzer = AudioAnalyzer()
        let decim = AudioAnalyzer.decimationFactor(for: sr)
        let winN = 2048 * decim
        let hop = Int((sr * 0.010).rounded())
        var mid = [Float](repeating: 0, count: winN)
        let side = [Float](repeating: 0, count: winN)
        var last = TactileFrame()

        for frameIdx in 0..<25 {
            let baseSample = frameIdx * hop
            for i in 0..<winN {
                let t = Double(baseSample + i) / sr
                let sub = sin(2.0 * .pi * 55.0 * t) * 0.25
                // Synthetic vowel /a/ at f0 = 145 Hz, F1 = 730 Hz, F2 = 1150 Hz
                var v = 0.0
                for h in 1...18 {
                    let hf = 145.0 * Double(h)
                    let g1 = exp(-pow((hf - 730.0) / 110.0, 2.0))
                    let g2 = exp(-pow((hf - 1150.0) / 140.0, 2.0))
                    v += sin(2.0 * .pi * hf * t) * (0.06 + 0.95 * g1 + 0.85 * g2) / Double(h)
                }
                mid[i] = Float(sub + v * 0.45)
            }
            last = analyzer.analyzeOfflineFrame(
                mid2048: mid,
                side2048: side,
                sampleRate: sr,
                now: Double(frameIdx) * 0.010,
                vocalMode: true,
                cinemaMode: false,
                sideFFT: true
            )
        }
        subVals.append(last.subBass)
        f0Vals.append(last.vocalPitchHz)
        f1Vals.append(last.f1Hz)
        f2Vals.append(last.f2Hz)
    }

    for i in 0..<rates.count {
        check(subVals[i] > 0.25, "SR \(rates[i]) subBass should be active (got \(subVals[i]))")
        check(abs(f0Vals[i] - 145.0) < 12.0, "SR \(rates[i]) f0 near 145 Hz (got \(f0Vals[i]))")
        check(abs(f1Vals[i] - 730.0) < 110.0, "SR \(rates[i]) F1 near 730 Hz (got \(f1Vals[i]))")
        check(abs(f2Vals[i] - 1150.0) < 160.0, "SR \(rates[i]) F2 near 1150 Hz (got \(f2Vals[i]))")
    }
    check(abs(f0Vals[0] - f0Vals[2]) < 8.0, "44.1 kHz vs 96 kHz f0 parity (got \(f0Vals[0]) vs \(f0Vals[2]))")
    check(abs(subVals[1] - subVals[2]) < 0.20, "48 kHz vs 96 kHz subBass parity (got \(subVals[1]) vs \(subVals[2]))")
}

// MARK: - 2. Int16 / Int32 / Float32 PCM Mic Decode (AA-2)

private func testPCMDecode() {
    print("-> [2/8] Live Mic PCM Decode (Float32 / Int16 / Int32)...")
    let n = 256
    var f32 = [Float](repeating: 0, count: n)
    var i16 = [Int16](repeating: 0, count: n)
    var i32 = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        let s = sin(2.0 * .pi * 440.0 * Double(i) / 48_000.0) * 0.5
        f32[i] = Float(s)
        i16[i] = Int16(s * 32767.0)
        i32[i] = Int32(s * 2147483647.0)
    }
    var outF = [Float](repeating: 0, count: n)
    var out16 = [Float](repeating: 0, count: n)
    var out32 = [Float](repeating: 0, count: n)

    let cF = f32.withUnsafeBytes { AudioAnalyzer.decodePCMToFloat(rawData: $0.baseAddress!, byteSize: $0.count, format: .float32, dest: &outF) }
    let c16 = i16.withUnsafeBytes { AudioAnalyzer.decodePCMToFloat(rawData: $0.baseAddress!, byteSize: $0.count, format: .int16, dest: &out16) }
    let c32 = i32.withUnsafeBytes { AudioAnalyzer.decodePCMToFloat(rawData: $0.baseAddress!, byteSize: $0.count, format: .int32, dest: &out32) }

    check(cF == n && c16 == n && c32 == n, "PCM decode counts match \(n)")
    var maxErr16: Float = 0
    var maxErr32: Float = 0
    for i in 0..<n {
        maxErr16 = max(maxErr16, abs(outF[i] - out16[i]))
        maxErr32 = max(maxErr32, abs(outF[i] - out32[i]))
    }
    check(maxErr16 < 0.001, "Int16 decode accuracy < 1e-3 (got \(maxErr16))")
    check(maxErr32 < 0.0001, "Int32 decode accuracy < 1e-4 (got \(maxErr32))")
}

// MARK: - 3. Phase-Vocoder < 1.5 Hz 808 Pitch (#94) & Sub Tightness (#78)

private func test808PitchAndTightness() {
    print("-> [3/8] Phase-Vocoder < 1.5 Hz 808 Pitch (#94) & Sub Tightness (#78)...")
    let sr = 48_000.0
    let hop = 480

    func measure808(freqHz: Double) -> (hz: Double, tightness: Float) {
        let analyzer = AudioAnalyzer()
        var mid = [Float](repeating: 0, count: 2048)
        let side = [Float](repeating: 0, count: 2048)
        var last = TactileFrame()
        for f in 0..<35 {
            let base = f * hop
            for i in 0..<2048 {
                let t = Double(base + i) / sr
                mid[i] = Float(sin(2.0 * .pi * freqHz * t) * 0.6)
            }
            last = analyzer.analyzeOfflineFrame(mid2048: mid, side2048: side, sampleRate: sr, now: Double(f) * 0.010, vocalMode: false, sideFFT: false)
        }
        return (last.melodic808Hz, last.subBassTightness)
    }

    let r73 = measure808(freqHz: 73.42)
    let r55 = measure808(freqHz: 55.00) // folds 55 -> 110 Hz
    check(abs(r73.hz - 73.42) < 1.5, "808 pitch 73.42 Hz precision < 1.5 Hz (got \(r73.hz))")
    check(abs(r55.hz - 110.0) < 1.5, "808 folded 55->110 Hz precision < 1.5 Hz (got \(r55.hz))")

    // Staccato kick burst in last 512 samples vs smooth sustained 808
    let kickAnalyzer = AudioAnalyzer()
    var kMid = [Float](repeating: 0, count: 2048)
    let kSide = [Float](repeating: 0, count: 2048)
    for i in (2048 - 420)..<2048 {
        let lt = Double(i - (2048 - 420)) / sr
        kMid[i] = Float(sin(2.0 * .pi * 70.0 * lt) * exp(-lt * 80.0) * 0.9)
    }
    let kickFrame = kickAnalyzer.analyzeOfflineFrame(mid2048: kMid, side2048: kSide, sampleRate: sr, now: 0.1, vocalMode: false, sideFFT: false)
    check(kickFrame.subBassTightness > r73.tightness, "Staccato kick tightness (\(kickFrame.subBassTightness)) > sustained 808 (\(r73.tightness))")
}

// MARK: - 4. Tempo & Swing Lock (120 / 92 Swung / 174 BPM)

private func testBeatGridAndSwing() {
    print("-> [4/8] BeatGridTracker (120 / 92 Swung / 174 BPM + Predictive Lookahead)...")
    func runPulseTrain(bpm: Double, swung: Bool) -> (out: BeatGridOutput, tracker: BeatGridTracker) {
        var tracker = BeatGridTracker()
        let period = 60.0 / bpm
        var last = BeatGridOutput()
        var nextBeat = 0.20
        var nextOffbeat = 0.20 + period * (swung ? 0.62 : 0.50)

        for step in 0..<700 { // 7.0 seconds at 100 Hz
            let t = Double(step) * 0.010
            var beatOn: Float = 0
            var offOn: Float = 0
            if t >= nextBeat {
                beatOn = 0.85
                nextBeat += period
            }
            if t >= nextOffbeat {
                offOn = 0.60
                nextOffbeat += period
            }
            last = tracker.update(now: t, dt: 0.010, beatOnset: beatOn, offbeatOnset: offOn)
        }
        return (last, tracker)
    }

    let r120 = runPulseTrain(bpm: 120.0, swung: false)
    let r92  = runPulseTrain(bpm: 92.0, swung: true)
    let r174 = runPulseTrain(bpm: 174.0, swung: false)

    check(abs(r120.out.beatBPM - 120.0) <= 1.5, "120 BPM lock ±1.5 (got \(r120.out.beatBPM))")
    check(abs(r92.out.beatBPM - 92.0) <= 1.5, "92 BPM swung lock ±1.5 (got \(r92.out.beatBPM))")
    check(r92.out.swingRatio > 0.56, "92 BPM swung ratio > 0.56 (got \(r92.out.swingRatio))")
    check(abs(r174.out.beatBPM - 174.0) <= 1.5, "174 BPM D&B lock ±1.5 (got \(r174.out.beatBPM))")
    check(r174.out.onsetDensity > r92.out.onsetDensity, "174 BPM onsetDensity (\(r174.out.onsetDensity)) > 92 BPM (\(r92.out.onsetDensity))")

    let nextPred = r120.tracker.nextPredictedBeatTime(after: 7.0)
    check(nextPred != nil && nextPred! > 7.0 && nextPred! <= 7.55, "nextPredictedBeatTime valid (got \(String(describing: nextPred)))")
    var subs = [Double](repeating: 0, count: 8)
    let subCount = r120.tracker.predictedSubdivisionTimes(from: 7.0, horizon: 0.8, subdivisions: 2, into: &subs)
    check(subCount >= 2 && subs[1] > subs[0], "predictedSubdivisionTimes produces ascending timestamps")
}

// MARK: - 5. #116 TinyML Held-Out Accuracy (>= 96%) & #65-#70 Genre Isolation

private func testTinyMLAndGenreIsolation() {
    print("-> [5/8] #116 TinyML Weights (< 4 KB), Held-Out Accuracy (>= 96%) & Genre Isolation...")
    let weightBytes = VibeTinyMLWeights.totalFloatCount * MemoryLayout<Float>.size
    check(weightBytes < 4096, "TinyML weights < 4 KB (got \(weightBytes) bytes)")

    var rng = TestRNG(2026_1217)
    let sr = 48_000.0
    let hop = 480
    var totalSamples = 0
    var correctSamples = 0
    var dropIsolationViolations = 0

    for cls in 0..<6 {
        for variant in 0..<3 {
            let totalFrames = 220
            let totalAudio = 2048 + totalFrames * hop
            var left = [Float](repeating: 0, count: totalAudio)
            var right = [Float](repeating: 0, count: totalAudio)

            let bpm = cls == 0 ? rng.uniform(122, 136) : (cls == 1 ? (variant == 0 ? 94.0 : 170.0) : 0)
            let gain = Float(rng.uniform(0.38, 0.66))
            let f808 = rng.uniform(46, 62)
            let fVoice = rng.uniform(125, 260)
            let chordRoot = rng.uniform(210, 310)

            for n in 0..<totalAudio {
                let t = Double(n) / sr
                let nL = Float(rng.uniform(-1, 1)), nR = Float(rng.uniform(-1, 1))
                switch cls {
                case 0:
                    let bp = (t * bpm / 60.0).truncatingRemainder(dividingBy: 1.0)
                    let kick = sin(Float(2.0 * .pi * (54.0 + 72.0 * exp(-bp * 26.0)) * bp / (bpm / 60.0))) * Float(exp(-bp * 14.0)) * 0.95
                    let sub = sin(Float(2.0 * .pi * f808 * t)) * 0.72
                    left[n] = (kick + sub + sin(Float(2.0 * .pi * 440.0 * t)) * 0.14) * gain
                    right[n] = (kick + sub + sin(Float(2.0 * .pi * 443.0 * t)) * 0.14) * gain
                case 1:
                    let bt = t * bpm / 60.0
                    let barP = bt.truncatingRemainder(dividingBy: 2.0)
                    let kt = (bt * (bpm > 155 ? 2.0 : 1.0)).truncatingRemainder(dividingBy: 1.0)
                    let kick = sin(Float(2.0 * .pi * 112.0 * kt / max(1, bpm / 60.0))) * Float(exp(-kt * 26.0)) * 0.62
                    let sp = abs(barP - 1.0)
                    let sn = (sp < 0.14 ? Float(exp(-sp * 32.0)) : 0) * (sin(Float(2.0 * .pi * 225.0 * t)) * 0.55 + nL * 0.7) * 0.95
                    let cr: Float = bpm > 150 ? tanhf(sin(Float(2.0 * .pi * 540.0 * t)) * 2.1) * 0.28 : 0
                    left[n] = (kick + sn + cr) * gain
                    right[n] = (kick + sn * 0.9 + cr * 0.85) * gain
                case 2:
                    let sp = (t * 3.1).truncatingRemainder(dividingBy: 1.0)
                    let env: Float = sp < 0.72 ? Float(sin(.pi * sp / 0.72)) : 0.04
                    var v: Float = 0
                    for h in 1...14 {
                        let hf = fVoice * Double(h)
                        if hf > 3400 { break }
                        let g1 = exp(-pow((hf - 680.0) / 140.0, 2.0))
                        let g2 = exp(-pow((hf - 1320.0) / 220.0, 2.0))
                        v += sin(Float(2.0 * .pi * hf * t)) * Float(0.10 + 0.90 * g1 + 0.85 * g2) / Float(h)
                    }
                    left[n] = v * env * gain * 1.2
                    right[n] = left[n]
                case 3:
                    let bp = t.truncatingRemainder(dividingBy: 1.15)
                    let lfeEnv: Float = bp < 0.65 ? Float(sin(.pi * bp / 0.65)) : Float(exp(-(bp - 0.65) * 4.0) * 0.35)
                    let lfe = (sin(Float(2.0 * .pi * 44.0 * t)) * 0.75 + sin(Float(2.0 * .pi * 62.0 * t)) * 0.55) * lfeEnv
                    let blast: Float = bp < 0.14 ? Float(exp(-bp * 20.0)) * 0.75 : 0
                    left[n] = (lfe + nL * blast) * gain
                    right[n] = (lfe - nR * blast) * gain
                case 4:
                    let sw = Float(0.45 + 0.55 * sin(2.0 * .pi * 0.32 * t))
                    let c = sin(Float(2.0 * .pi * chordRoot * t)) * 0.45 + sin(Float(2.0 * .pi * chordRoot * 1.25 * t)) * 0.38 + sin(Float(2.0 * .pi * chordRoot * 0.5 * t)) * 0.42 * sw
                    left[n] = c * sw * gain
                    right[n] = c * 0.88 * sw * gain
                default:
                    let pad = sin(Float(2.0 * .pi * 88.0 * t)) * 0.032 + nL * 0.003
                    left[n] = pad
                    right[n] = sin(Float(2.0 * .pi * 88.3 * t)) * 0.032 + nR * 0.003
                }
            }

            let analyzer = AudioAnalyzer()
            var intel = VibeIntelligence()
            var mid = [Float](repeating: 0, count: 2048)
            var side = [Float](repeating: 0, count: 2048)
            var feat = [Float](repeating: 0, count: 12)

            for f in 0..<totalFrames {
                let start = f * hop
                for i in 0..<2048 {
                    mid[i] = (left[start + i] + right[start + i]) * 0.5
                    side[i] = (left[start + i] - right[start + i]) * 0.5
                }
                let frame = analyzer.analyzeOfflineFrame(mid2048: mid, side2048: side, sampleRate: sr, now: Double(f) * 0.010, vocalMode: true, cinemaMode: true, sideFFT: true)
                if f >= 70 && f % 10 == 0 && !frame.isSilent {
                    // Check genre isolation on EDM drops: #66 Orchestral and #70 Ambient MUST stay 0!
                    if frame.scene.dropWeight > 0.25 || frame.kickOnset > 0.20 {
                        if frame.scene.orchestralWeight != 0 || frame.scene.ambientWeight != 0 {
                            dropIsolationViolations += 1
                        }
                    }
                    let inp = VibeIntelligenceInput(
                        dt: frame.measuredDt, subBass: frame.subBass, kickAvg: frame.kickAvg,
                        kickOnset: frame.kickOnset, rhythmEnergy: frame.rhythmEnergy,
                        vocalEnergy: frame.vocalEnergy, vocalTonality: frame.vocalTonality,
                        cinemaLFE: frame.cinemaLFE, cinemaDialogMask: frame.cinemaDialogMask,
                        stereoWidth: frame.stereoWidth, harmonicWarmth: frame.harmonicWarmth,
                        onsetDensity: frame.onsetDensity, guitarCrunch: frame.guitarCrunch,
                        orchestralSwell: frame.orchestralSwell, ambientDriftRaw: frame.ambientDrift,
                        climaxLift: frame.climaxLift, beatBPM: frame.beatBPM, isSilent: false
                    )
                    VibeIntelligence.fillFeatures(from: inp, into: &feat)
                    _ = intel.runForwardPass(features: feat)
                    totalSamples += 1
                    if intel.dominantClass.rawValue == cls { correctSamples += 1 }
                }
            }
        }
    }

    let acc = Double(correctSamples) / Double(max(1, totalSamples))
    print(String(format: "   TinyML held-out accuracy: %.2f%% (%d/%d)", acc * 100, correctSamples, totalSamples))
    check(acc >= 0.96, "TinyML held-out accuracy >= 96% (got \(acc * 100)%)")
    check(dropIsolationViolations == 0, "Zero #66/#70 genre-isolation violations during drops (got \(dropIsolationViolations))")
}

// MARK: - 6. VibeLink Delay Alignment, 400 ms Velvet Fade-In & #107 Self-Echo

private func testVibeLinkSync() {
    print("-> [6/8] VibeLink Bluetooth Delay, 400 ms Velvet Fade-In & #107 Self-Echo...")
    let link = VibeLinkCoordinator()
    link.configureRouteForTesting(deviceUID: "airpods-test", isBluetooth: true, halLatencyMs: 20, userOffsetMs: 0)
    check(link.activeDelayMs(bypass: false) == 150, "BT delay = 130 + 20 = 150 ms (got \(link.activeDelayMs(bypass: false)))")
    check(link.activeDelayMs(bypass: true) == 0, "Bypass delay = 0 ms")

    // Inject an impulse at tick 10; verify it emerges at tick 25 (150 ms = 15 ticks later)
    var peakTick = -1
    for tick in 0..<40 {
        var f = TactileFrame()
        f.isSilent = false
        f.measuredDt = 0.010
        f.kickOnset = (tick == 10) ? 0.95 : 0.0
        let state = link.processFrame(f, now: Double(tick) * 0.010, isLiveMic: false, isRingtone: false)
        if state.frame.kickOnset > 0.90 { peakTick = tick }
    }
    check(peakTick == 25, "BT 150 ms impulse arrived at exact tick 25 (got \(peakTick))")

    // Verify Live Mic bypasses delay immediately (0 ticks)
    link.reset()
    var micFrame = TactileFrame()
    micFrame.isSilent = false
    micFrame.kickOnset = 0.88
    let micOut = link.processFrame(micFrame, now: 1.0, isLiveMic: true, isRingtone: false)
    check(micOut.activeDelayMs == 0 && micOut.frame.kickOnset > 0.85, "Live Mic bypasses BT delay (0 ms)")

    // Unified 400 ms Velvet Fade-In after >= 0.45 s silence
    link.configureRouteForTesting(deviceUID: "wired", isBluetooth: false, halLatencyMs: 0, userOffsetMs: 0)
    link.reset()
    for tick in 0..<60 {
        var s = TactileFrame(); s.isSilent = true; s.measuredDt = 0.010
        _ = link.processFrame(s, now: Double(tick) * 0.010, isLiveMic: false, isRingtone: false)
    }
    var gains: [Float] = []
    for tick in 0..<45 {
        var a = TactileFrame(); a.isSilent = false; a.measuredDt = 0.010
        let st = link.processFrame(a, now: 0.60 + Double(tick) * 0.010, isLiveMic: false, isRingtone: false)
        gains.append(st.velvetFadeInGain)
    }
    check(gains[0] < 0.05 && gains[20] > 0.45 && gains[20] < 0.65 && gains[42] >= 0.99, "400 ms Velvet Fade-In smooth ramp (g0=\(gains[0]), g20=\(gains[20]), g42=\(gains[42]))")

    // #107 Taptic self-echo blanking window (~22 ms)
    link.recordTapticActuation(at: 10.0, level: 0.50)
    check(link.isTapticSelfEchoWindow(at: 10.010), "#107 self-echo blank active at +10 ms")
    check(!link.isTapticSelfEchoWindow(at: 10.035), "#107 self-echo blank expired at +35 ms")
}

// MARK: - 7. Monitors (#110 OutputRoute, #113 Ringtone Anti-Hijack, #109 AppFocus Sustain Guard)

private func testMonitors() {
    print("-> [7/8] OutputRouteMonitor (#110), RingtoneMonitor (#113) & AppFocusMonitor (#109)...")
    // #110 True Headphone classification
    check(!OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeHDMI, dataSource: nil, uid: "hdmi0", name: "LG OLED HDMI"), "HDMI excluded")
    check(!OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeDisplayPort, dataSource: nil, uid: "dp0", name: "Studio Display"), "DisplayPort excluded")
    check(!OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeAirPlay, dataSource: nil, uid: "ap0", name: "Living Room HomePod"), "AirPlay excluded")
    check(!OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeVirtual, dataSource: nil, uid: "bh0", name: "BlackHole 2ch"), "Virtual driver excluded")
    check(!OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeBuiltIn, dataSource: 0x6973706B, uid: "builtin", name: "MacBook Pro Speakers"), "Internal speakers excluded")
    check(!OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeBluetooth, dataSource: nil, uid: "bt-spk", name: "JBL Flip 6 Speaker"), "BT speaker excluded")
    check(OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeBuiltIn, dataSource: 0x6864706E, uid: "builtin", name: "External Headphones"), "3.5 mm headphones included")
    check(OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeBluetooth, dataSource: nil, uid: "bt-ap", name: "Sahib's AirPods Pro"), "AirPods Pro included")
    check(OutputRouteMonitor.classifyIsHeadphoneOutput(transport: kAudioDeviceTransportTypeUSB, dataSource: nil, uid: "usb-dac", name: "Apple USB-C to 3.5mm Headphone Jack Adapter"), "USB Headphone DAC included")

    // #113 Ringtone anti-hijack
    check(RingtoneMonitor.isCallProcess(bundleID: "com.apple.FaceTime"), "FaceTime allowed for Ringtone Sync")
    check(RingtoneMonitor.isCallProcess(bundleID: "us.zoom.xos"), "Zoom allowed for Ringtone Sync")
    check(!RingtoneMonitor.isCallProcess(bundleID: "com.hnc.Discord"), "Discord blocked from Ringtone hijack (#113)")
    check(!RingtoneMonitor.isCallProcess(bundleID: "com.tinyspeck.slackmacgap"), "Slack blocked from Ringtone hijack (#113)")
    check(!RingtoneMonitor.isCallProcess(bundleID: "net.whatsapp.WhatsApp"), "WhatsApp blocked from Ringtone hijack (#113)")
    check(!RingtoneMonitor.isCallProcess(bundleID: "ru.keepcoder.Telegram"), "Telegram blocked from Ringtone hijack (#113)")

    // #109 AppFocus >= 350 ms chime sustain guard
    let chimeEntry = AppFocusMonitor.WatchedEntry(objID: 42, bundleID: "com.apple.mail", family: "com.apple.mail", displayLabel: "MAIL", isYouTubeDedicated: false, isDedicatedMedia: false)
    let early = AppFocusMonitor.selectSnapshot(target: .playingNow, entries: [chimeEntry], activeFamilies: ["com.apple.mail"], lockedFamily: nil, activeSince: ["com.apple.mail": 10.0], now: 10.15)
    check(early.snapshot.processIDs.isEmpty && early.needsSustainRecheck, "150 ms chime blocked by #109 sustain guard")
    let sustained = AppFocusMonitor.selectSnapshot(target: .playingNow, entries: [chimeEntry], activeFamilies: ["com.apple.mail"], lockedFamily: nil, activeSince: ["com.apple.mail": 10.0], now: 10.40)
    check(sustained.snapshot.processIDs == [42] && !sustained.needsSustainRecheck, "400 ms sustained app locks cleanly")
}

// MARK: - 8. 100,000-Frame Adversarial Chaos & Fuzzing Suite (Tier 2)

private func test100kChaosFuzz() {
    print("-> [8/8] 100,000-Frame Adversarial Chaos & NaN/Inf/Subnormal/Negative-dt Fuzz...")
    let analyzer = AudioAnalyzer()
    let link = VibeLinkCoordinator()
    var beat = BeatGridTracker()
    var drop = DropAndDynamicsTracker()
    var studio = StudioAccessoryDSP()
    var vib = VibratoTracker()
    var intel = VibeIntelligence()

    var rng = TestRNG(0xDEADBEEF_2026)
    var mid = [Float](repeating: 0, count: 2048)
    var side = [Float](repeating: 0, count: 2048)

    let hostileFloats: [Float] = [.nan, .infinity, -.infinity, Float.leastNonzeroMagnitude, -Float.leastNonzeroMagnitude, 1e9, -1e9, 0, -0.0, 0.5]
    let hostileDts: [Double] = [-10.0, -0.001, 0.0, 0.0001, 0.010, 0.050, 999.0, .nan, .infinity]
    let sampleRates: [Double] = [44_100, 48_000, 96_000, 192_000, 0, -48_000, .nan]

    var nonFiniteCount = 0
    var spectrumAllocViolations = 0

    // 2,000 full 2048-pt AudioAnalyzer offline frames + 100,000 direct DSP/Intelligence/Link frames
    for i in 0..<2_000 {
        let mode = i % 5
        for k in 0..<2048 {
            if mode == 0 {
                mid[k] = hostileFloats[Int(rng.next() % UInt64(hostileFloats.count))]
                side[k] = hostileFloats[Int(rng.next() % UInt64(hostileFloats.count))]
            } else if mode == 1 {
                mid[k] = Float(rng.uniform(-1e6, 1e6))
                side[k] = Float(rng.uniform(-1e6, 1e6))
            } else {
                mid[k] = Float(rng.uniform(-1.0, 1.0))
                side[k] = Float(rng.uniform(-1.0, 1.0))
            }
        }
        let sr = sampleRates[i % sampleRates.count]
        let now = (i % 17 == 0) ? -5.0 : Double(i) * 0.010
        let f = analyzer.analyzeOfflineFrame(mid2048: mid, side2048: side, sampleRate: sr, now: now, vocalMode: (i % 3 == 0), cinemaMode: (i % 4 == 0), liveMic: (i % 7 == 0), pendingClap: hostileFloats[i % hostileFloats.count], sideFFT: (i % 2 == 0))
        if !isFrameFinite(f) { nonFiniteCount += 1 }
        if !f.spectrum.isEmpty { spectrumAllocViolations += 1 }
    }

    for i in 0..<100_000 {
        let h1 = hostileFloats[Int(rng.next() % UInt64(hostileFloats.count))]
        let h2 = hostileFloats[Int(rng.next() % UInt64(hostileFloats.count))]
        let h3 = hostileFloats[Int(rng.next() % UInt64(hostileFloats.count))]
        let rawDt = hostileDts[i % hostileDts.count]
        let dt = vibeSafeDt(rawDt)
        let now = Double(i) * 0.010

        let bOut = beat.update(now: now, dt: dt, beatOnset: h1, offbeatOnset: h2)
        let dOut = drop.update(DropDynamicsInput(now: now, dt: dt, highBandNorm: h1, subNorm: h2, kickNorm: h3, macroEnergy: h1, bassCentroidHz: Double(h2), beatConfidence: bOut.beatConfidence, beatPhase: bOut.beatPhase, dropBloom: h3))
        let sOut = studio.update(StudioAccessoryInput(dt: dt, hatBandNorm: h1, crashBandNorm: h2, snareBodyNorm: h3, snapBandNorm: h1, chordBandNorm: h2, crunchBandNorm: h3, pluckBandNorm: h1, padSubNorm: h2, widthRatio: h3, voicedGate: h1, kickOnset: h2, rhythmOnset: h3, kickEnv: h1, kickNorm: h2, bpm: bOut.beatBPM))
        let vOut = vib.update(now: now, dt: dt, pitchHz: Double(h1), voiced: (i % 2 == 0))
        let sc = intel.update(VibeIntelligenceInput(dt: dt, subBass: h1, kickAvg: h2, kickOnset: h3, rhythmEnergy: h1, vocalEnergy: h2, vocalTonality: h3, cinemaLFE: h1, cinemaDialogMask: h2, stereoWidth: h3, harmonicWarmth: h1, onsetDensity: bOut.onsetDensity, guitarCrunch: sOut.guitarCrunch, orchestralSwell: sOut.orchestralSwell, ambientDriftRaw: sOut.ambientDriftRaw, climaxLift: dOut.climaxLift, beatBPM: bOut.beatBPM, isSilent: (i % 11 == 0)))

        var frame = TactileFrame()
        frame.measuredDt = dt
        frame.subBass = vibeSanitizeFloat(h1, min: 0, max: 1)
        frame.kickOnset = vibeSanitizeFloat(h2, min: 0, max: 1)
        frame.dropBloom = vibeSanitizeFloat(h3, min: 0, max: 1)
        frame.vibratoWave = vOut
        frame.scene = sc
        frame.isSilent = (i % 13 == 0)
        let synced = link.processFrame(frame, now: now, isLiveMic: (i % 9 == 0), isRingtone: false)

        if !bOut.beatBPM.isFinite || !bOut.beatPhase.isFinite || !dOut.riserTension.isFinite ||
           !sOut.hiHatShimmer.isFinite || !vOut.isFinite || !isFrameFinite(synced.frame) ||
           !synced.velvetFadeInGain.isFinite || !synced.transitionDeclickGain.isFinite {
            nonFiniteCount += 1
        }
    }

    check(nonFiniteCount == 0, "100,000-frame chaos fuzz: 0 non-finite values (got \(nonFiniteCount))")
    check(spectrumAllocViolations == 0, "Zero spectrum allocations when computeSpectrum == false (got \(spectrumAllocViolations))")
}

// MARK: - Entry Point

@main
struct Phase1DSPTestsMain {
    static func main() {
        print("=== VibePAD V5 — STOP GATE 1 DSP & CORE VERIFICATION ===")
        testMultiSampleRateParity()
        testPCMDecode()
        test808PitchAndTightness()
        testBeatGridAndSwing()
        testTinyMLAndGenreIsolation()
        testVibeLinkSync()
        testMonitors()
        test100kChaosFuzz()

        print("=== SUMMARY: \(TestCounter.shared.passed) passed, \(TestCounter.shared.failed) failed ===")
        if TestCounter.shared.failed > 0 { exit(1) }
    }
}
