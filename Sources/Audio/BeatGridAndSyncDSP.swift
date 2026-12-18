// BeatGridAndSyncDSP.swift
// VibePAD V5 — Zero-Allocation Beat-Grid, Drop Dynamics & Studio Accessory DSP
//
// Pure value-type DSP helpers (no hardware, no FFT, no heap allocation after init) consumed by
// AudioAnalyzer on its dspQueue at 100 Hz. Every smoothing constant is expressed as a time constant
// (`exp(-dt / tau)`) so macOS timer jitter never changes feel (#93).

import Foundation

// MARK: - Continuous-Time Filter Helpers (#93)

@inline(__always)
func vibeAlpha(_ dt: Float, tau: Float) -> Float {
    guard dt.isFinite, tau > 1e-6 else { return 1 }
    return 1.0 - expf(-max(0, dt) / tau)
}

@inline(__always)
func vibeDecay(_ dt: Float, tau: Float) -> Float {
    guard dt.isFinite, tau > 1e-6 else { return 0 }
    return expf(-max(0, dt) / tau)
}

/// Clamps a possibly jittery/hostile timer delta into a safe measured `dt`.
@inline(__always)
func vibeSafeDt(_ dt: Double) -> Float {
    guard dt.isFinite else { return 0.010 }
    return Float(min(0.100, max(0.002, dt)))
}

/// One-pole follower with separate attack/release time constants.
struct EnvelopeFollower: Sendable {
    var value: Float = 0

    @inline(__always)
    mutating func update(_ target: Float, dt: Float, attackTau: Float, releaseTau: Float) -> Float {
        let tau = target > value ? attackTau : releaseTau
        value += (target - value) * vibeAlpha(dt, tau: tau)
        if !value.isFinite { value = 0 }
        return value
    }

    mutating func reset(_ v: Float = 0) { value = v }
}

// MARK: - Beat-Grid Tracker (#18, #32, #75)

struct BeatGridOutput: Sendable {
    var beatBPM: Double = 0
    var beatPhase: Float = 0
    var isDownbeat: Bool = false
    var beatConfidence: Float = 0
    var onsetDensity: Float = 0
    var swingRatio: Float = 0.5
}

/// Fixed-capacity onset-ring tempo tracker: IOI histogram (60–190 BPM, octave guard), phase-locked
/// beat clock, 4-beat bar counter, swing estimator and onset density. Zero heap allocations.
struct BeatGridTracker: Sendable {
    static let capacity = 64
    static let minBPM = 60
    static let maxBPM = 190
    static let binCount = maxBPM - minBPM + 1

    private var onsetTimes: [Double]
    private var onsetStrengths: [Float]
    private var onsetCount = 0
    private var onsetHead = 0

    private var hist: [Float]
    private var smoothHist: [Float]

    private(set) var bpm: Double = 0
    private(set) var confidence: Float = 0
    private var phase: Float = 0
    private var beatIndex = 0
    private var barEnergy: [Float] = [0, 0, 0, 0]
    private var downbeatBeat = 0
    private var lastOnsetTime: Double = -1
    private var lastEstimateTime: Double = 0
    private var wasKickAbove = false
    private var wasOffbeatAbove = false
    private var swingAcc: Float = 0.5
    private var swingWeight: Float = 0
    private var densityEMA: Float = 0
    private var lastTime: Double = 0
    private var downbeatFlag = false

    init() {
        onsetTimes = [Double](repeating: 0, count: Self.capacity)
        onsetStrengths = [Float](repeating: 0, count: Self.capacity)
        hist = [Float](repeating: 0, count: Self.binCount)
        smoothHist = [Float](repeating: 0, count: Self.binCount)
    }

    /// Full reset on > 2.5 s beat loss, silence sleep, track change or app switch.
    mutating func reset() {
        onsetCount = 0
        onsetHead = 0
        bpm = 0
        confidence = 0
        phase = 0
        beatIndex = 0
        for i in 0..<4 { barEnergy[i] = 0 }
        downbeatBeat = 0
        lastOnsetTime = -1
        wasKickAbove = false
        wasOffbeatAbove = false
        swingAcc = 0.5
        swingWeight = 0
        densityEMA = 0
        downbeatFlag = false
    }

    /// Smoothly retarget instead of hard reset (Automix crossfade bridge, #101).
    mutating func softenForTransition() {
        confidence *= 0.5
    }

    var currentBPM: Double { bpm }
    var currentPhase: Float { phase }

    /// Time of the next predicted beat strictly after `time` (nil when unlocked). Powers #75 predictive sync.
    func nextPredictedBeatTime(after time: Double) -> Double? {
        guard bpm > 0, confidence > 0.2 else { return nil }
        let period = 60.0 / bpm
        let dtSincePhase = max(0, time - lastTime)
        let phaseNow = Double(phase) + dtSincePhase / period
        let frac = phaseNow - floor(phaseNow)
        return time + (1.0 - frac) * period
    }

    /// Predicted subdivision timestamps (e.g. 1 = beats, 2 = eighths) for the next `horizon` seconds.
    /// Writes into `out` (caller-owned fixed buffer) and returns the number of timestamps produced.
    func predictedSubdivisionTimes(
        from time: Double,
        horizon: Double,
        subdivisions: Int,
        into out: inout [Double]
    ) -> Int {
        guard bpm > 0, confidence > 0.2, subdivisions > 0, horizon > 0, !out.isEmpty else { return 0 }
        let step = 60.0 / bpm / Double(subdivisions)
        let dtSincePhase = max(0, time - lastTime)
        let period = 60.0 / bpm
        let phaseNow = Double(phase) + dtSincePhase / period
        let frac = phaseNow * Double(subdivisions)
        let fracPart = frac - floor(frac)
        var t = time + (1.0 - fracPart) * step
        var n = 0
        while t <= time + horizon, n < out.count {
            out[n] = t
            n += 1
            t += step
        }
        return n
    }

    /// Feed one analyzer tick. `beatOnset` = kick/snare strength, `offbeatOnset` = hat/rhythm onset for swing.
    mutating func update(
        now: Double,
        dt: Float,
        beatOnset: Float,
        offbeatOnset: Float
    ) -> BeatGridOutput {
        downbeatFlag = false
        lastTime = now

        // Beat loss reset
        if lastOnsetTime > 0, now - lastOnsetTime > 2.5, bpm > 0 {
            reset()
        }

        // Rising-edge onset registration
        let isOnsetNow = beatOnset > 0.18
        if isOnsetNow && !wasKickAbove {
            registerOnset(now: now, strength: min(1.0, beatOnset))
        }
        wasKickAbove = isOnsetNow

        let isOffNow = offbeatOnset > 0.22
        if isOffNow && !wasOffbeatAbove, bpm > 0, confidence > 0.35 {
            accumulateSwing(strength: offbeatOnset)
        }
        wasOffbeatAbove = isOffNow

        // Re-estimate tempo every 250 ms
        if now - lastEstimateTime > 0.25 {
            lastEstimateTime = now
            estimateTempo(now: now)
        }

        // Phase advance at actual dt + phase correction on strong kicks
        if bpm > 0 {
            let inc = dt * Float(bpm / 60.0)
            phase += inc
            while phase >= 1.0 {
                phase -= 1.0
                beatIndex = (beatIndex + 1) & 3
                if beatIndex == downbeatBeat { downbeatFlag = true }
            }
        }

        // Density: onsets per second (EMA)
        densityEMA *= vibeDecay(dt, tau: 1.0)

        let density = min(1.0, max(0.0, (densityEMA - 2.0) / 6.0))
        return BeatGridOutput(
            beatBPM: bpm,
            beatPhase: phase,
            isDownbeat: downbeatFlag,
            beatConfidence: confidence,
            onsetDensity: density,
            swingRatio: swingWeight > 1.5 ? min(0.72, max(0.5, swingAcc)) : 0.5
        )
    }

    private mutating func registerOnset(now: Double, strength: Float) {
        if lastOnsetTime > 0, now - lastOnsetTime < 0.055 { return }
        let idx = onsetHead
        onsetTimes[idx] = now
        onsetStrengths[idx] = strength
        onsetHead = (onsetHead + 1) % Self.capacity
        onsetCount = min(Self.capacity, onsetCount + 1)
        lastOnsetTime = now
        densityEMA += 1.0

        guard bpm > 0 else { return }
        // Phase lock: nudge toward nearest integer beat
        var err = phase
        if err > 0.5 { err -= 1.0 }
        if abs(err) < 0.38 {
            phase -= err * (0.16 + 0.12 * strength)
            if phase < 0 { phase += 1.0 }
            if phase >= 1.0 { phase -= 1.0 }
        }
        // Bar accumulation: strong onsets near the beat boundary vote for the downbeat slot
        if abs(err) < 0.25 {
            barEnergy[beatIndex] = barEnergy[beatIndex] * 0.96 + strength
            var best = 0
            for i in 1..<4 where barEnergy[i] > barEnergy[best] { best = i }
            downbeatBeat = best
        }
    }

    private mutating func accumulateSwing(strength: Float) {
        // Off-beat 8th positions live between 0.40 and 0.75 of the beat
        let p = phase
        guard p > 0.40, p < 0.75 else { return }
        let w = min(1.0, strength)
        if swingWeight < 0.5 {
            swingAcc = p
        } else {
            // EMA tracks real-time swing transitions without early lock-in bias
            swingAcc += (p - swingAcc) * (0.24 * w)
        }
        swingWeight = min(24.0, swingWeight + w)
    }

    private mutating func estimateTempo(now: Double) {
        guard onsetCount >= 4 else {
            confidence *= 0.9
            return
        }
        for i in 0..<Self.binCount { hist[i] = 0 }

        let cap = Self.capacity
        let n = onsetCount
        // Iterate newest -> oldest within last 8 s; prioritize direct consecutive IOIs (b == a + 1)
        // so fast tempos (e.g. 174 BPM D&B) never lose to their half-time subharmonic (87 BPM).
        var total: Float = 0
        for a in 0..<n {
            let ia = (onsetHead - 1 - a + cap * 2) % cap
            let ta = onsetTimes[ia]
            if now - ta > 8.0 { break }
            let sa = onsetStrengths[ia]
            for b in (a + 1)..<max(a + 1, min(n, a + 5)) {
                let ib = (onsetHead - 1 - b + cap * 2) % cap
                let ioi = ta - onsetTimes[ib]
                if ioi > 4.2 { break }
                if ioi < 0.24 { continue }
                let stepGap = b - a
                // Matched multi-beat span (k == stepGap) averages out 10 ms tick quantization at high BPM
                // without voting for half-time subharmonics!
                let spanWeight: Float = stepGap == 1 ? 1.0 : (stepGap == 2 ? 1.45 : (stepGap == 3 ? 1.25 : 1.10))
                let w0 = sa * onsetStrengths[ib]
                let exactBPM = 60.0 * Double(stepGap) / ioi
                if exactBPM >= Double(Self.minBPM) - 0.5 && exactBPM <= Double(Self.maxBPM) + 0.5 {
                    let bin = Int((exactBPM - Double(Self.minBPM)).rounded())
                    if bin >= 0 && bin < Self.binCount {
                        let w = w0 * spanWeight
                        hist[bin] += w
                        total += w
                    }
                }
                // Secondary missed-beat tolerance (1 skipped beat between consecutive onsets)
                if stepGap == 1 {
                    let missedBPM = 120.0 / ioi
                    if missedBPM >= Double(Self.minBPM) - 0.5 && missedBPM <= Double(Self.maxBPM) + 0.5 {
                        let bin = Int((missedBPM - Double(Self.minBPM)).rounded())
                        if bin >= 0 && bin < Self.binCount {
                            let w = w0 * 0.25
                            hist[bin] += w
                            total += w
                        }
                    }
                }
            }
        }
        guard total > 0.3 else {
            confidence *= 0.9
            return
        }

        // Smooth (±1.5 bins) + gentle log-domain tempo prior centered at 120 BPM (σ = 1.15 octave)
        var bestBin = 0
        var bestVal: Float = -1
        for i in 0..<Self.binCount {
            let l2 = i > 1 ? hist[i - 2] * 0.3 : 0
            let l1 = i > 0 ? hist[i - 1] * 0.7 : 0
            let r1 = i < Self.binCount - 1 ? hist[i + 1] * 0.7 : 0
            let r2 = i < Self.binCount - 2 ? hist[i + 2] * 0.3 : 0
            let s = hist[i] + l1 + r1 + l2 + r2
            let bpmHere = Double(Self.minBPM + i)
            let oct = log2(bpmHere / 120.0)
            let prior = Float(exp(-0.5 * (oct / 1.15) * (oct / 1.15)))
            smoothHist[i] = s
            let scored = s * prior
            if scored > bestVal {
                bestVal = scored
                bestBin = i
            }
        }

        // Octave guard: prefer double-time candidate when it carries strong direct support
        var chosen = bestBin
        let dbl = (Self.minBPM + bestBin) * 2 - Self.minBPM
        if dbl >= 0, dbl < Self.binCount, smoothHist[dbl] >= smoothHist[bestBin] * 0.68, Self.minBPM + bestBin < 95 {
            chosen = dbl
        }
        // Refine to sub-BPM using weighted parabolic interpolation
        var refined = Double(Self.minBPM + chosen)
        if chosen > 0, chosen < Self.binCount - 1 {
            let l = smoothHist[chosen - 1], c = smoothHist[chosen], r = smoothHist[chosen + 1]
            let denom = l - 2 * c + r
            if abs(denom) > 1e-6 {
                refined += Double(max(-0.5, min(0.5, 0.5 * (l - r) / denom)))
            }
        }

        let peakShare = smoothHist[chosen] / max(1e-6, smoothHist.reduce(0, +) / 3.0)
        let newConf = min(1.0, max(0.0, peakShare * 1.4)) * min(1.0, Float(onsetCount) / 10.0)

        if bpm <= 0 {
            bpm = refined
            // Instant initial phase lock to the most recent onset
            if lastOnsetTime > 0, refined > 0 {
                let elapsedBeats = max(0, (now - lastOnsetTime) * refined / 60.0)
                phase = Float(elapsedBeats - floor(elapsedBeats))
            }
        } else {
            let diff = refined - bpm
            if abs(diff) > bpm * 0.08 {
                bpm += diff * 0.5
            } else {
                bpm += diff * 0.2
            }
        }
        confidence += (newConf - confidence) * 0.45
        if !confidence.isFinite { confidence = 0 }
    }
}

// MARK: - Drop & Dynamics Tracker (Riser, Pre-Drop, Countdown #120, Tape-Stop #29, Climax #55)

struct DropDynamicsInput: Sendable {
    var now: Double
    var dt: Float
    var highBandNorm: Float        // 2–8 kHz normalized energy (noise / riser build)
    var subNorm: Float
    var kickNorm: Float
    var macroEnergy: Float         // sub + kick + mid combined (0...1)
    var bassCentroidHz: Double
    var beatConfidence: Float
    var beatPhase: Float
    var dropBloom: Float
}

struct DropDynamicsOutput: Sendable {
    var riserTension: Float = 0
    var preDropSilence: Bool = false
    var countdownPulse: Float = 0
    var tapeStopDive: Float = 0
    var climaxLift: Float = 0
}

struct DropAndDynamicsTracker: Sendable {
    private var shortHigh = EnvelopeFollower()
    private var longHigh = EnvelopeFollower()
    private var tension: Float = 0
    private var silenceRun: Float = 0
    private var preDropActive = false
    private var prevCentroid: Double = 78
    private var diveEMA: Float = 0
    private var diveOut: Float = 0
    private var shortMacro = EnvelopeFollower()
    private var longMacro = EnvelopeFollower()
    private var climax: Float = 0
    private var lastBloom: Float = 0

    mutating func reset() {
        shortHigh.reset(); longHigh.reset()
        tension = 0; silenceRun = 0; preDropActive = false
        diveEMA = 0; diveOut = 0
        shortMacro.reset(); longMacro.reset()
        climax = 0; lastBloom = 0
    }

    mutating func update(_ i: DropDynamicsInput) -> DropDynamicsOutput {
        let dt = i.dt
        var out = DropDynamicsOutput()

        // ---- Riser tension: sustained rise of high-band energy while sub thins out
        let sHigh = shortHigh.update(i.highBandNorm, dt: dt, attackTau: 0.35, releaseTau: 0.35)
        let lHigh = longHigh.update(i.highBandNorm, dt: dt, attackTau: 3.2, releaseTau: 3.2)
        let slope = sHigh - lHigh
        var target = max(0, min(1, slope * 3.6)) * (1.0 - min(1, i.subNorm * 0.65))
        if i.dropBloom > 0.30 && i.dropBloom >= lastBloom { target = 0 }   // detonation resets the riser
        lastBloom = i.dropBloom
        let tau: Float = target > tension ? 0.45 : 0.30
        tension += (target - tension) * vibeAlpha(dt, tau: tau)
        if !tension.isFinite { tension = 0 }
        out.riserTension = min(1, max(0, tension))

        // ---- Pre-drop silence/breath window (60–280 ms)
        if tension > 0.45 && i.macroEnergy < 0.14 {
            silenceRun += dt
        } else {
            silenceRun = max(0, silenceRun - dt * 3)
        }
        preDropActive = silenceRun >= 0.060 && silenceRun <= 0.280
        out.preDropSilence = preDropActive

        // ---- #120 Build-Up Countdown Acceleration (1/4 -> 1/8 -> 1/16)
        if i.beatConfidence > 0.65 && tension > 0.35 {
            let subdiv: Float = tension < 0.55 ? 1 : (tension < 0.80 ? 2 : 4)
            let sp = i.beatPhase * subdiv
            let frac = sp - floorf(sp)
            out.countdownPulse = min(1, expf(-frac * 5.5) * (0.35 + 0.65 * tension))
        }

        // ---- #29 Tape-stop pitch dive: sustained fast downward bass-centroid velocity
        let present = i.subNorm + i.kickNorm > 0.15
        if present, prevCentroid > 1, i.bassCentroidHz > 1 {
            let octVel = Float(log2(i.bassCentroidHz / prevCentroid)) / max(0.002, dt)
            diveEMA += (octVel - diveEMA) * vibeAlpha(dt, tau: 0.12)
        } else {
            diveEMA *= vibeDecay(dt, tau: 0.10)
        }
        prevCentroid = i.bassCentroidHz
        let diveTarget = max(0, min(1, (-diveEMA - 0.7) / 2.2))
        diveOut += (diveTarget - diveOut) * vibeAlpha(dt, tau: diveTarget > diveOut ? 0.06 : 0.25)
        out.tapeStopDive = min(1, max(0, diveOut))

        // ---- #55 Final-chorus climax lift (~20 s rolling arc)
        let sM = shortMacro.update(i.macroEnergy, dt: dt, attackTau: 2.5, releaseTau: 2.5)
        let lM = longMacro.update(i.macroEnergy, dt: dt, attackTau: 20.0, releaseTau: 20.0)
        let liftTarget = (sM > 0.50) ? max(0, min(1, (sM - lM * 1.08) * 3.2)) : 0
        climax += (liftTarget - climax) * vibeAlpha(dt, tau: liftTarget > climax ? 1.2 : 2.5)
        out.climaxLift = min(1, max(0, climax))
        return out
    }
}

// MARK: - Studio Accessory DSP (#15 #16 #17 #92 #122 + genre raw features #65–#70)

struct StudioAccessoryInput: Sendable {
    var dt: Float
    var hatBandNorm: Float          // 2.8–6 kHz norm
    var crashBandNorm: Float        // > 3.5 kHz norm
    var snareBodyNorm: Float        // 180–280 Hz norm
    var snapBandNorm: Float         // 1.2–4.2 kHz norm
    var chordBandNorm: Float        // 180–900 Hz norm
    var crunchBandNorm: Float       // 420–1400 Hz norm
    var pluckBandNorm: Float        // 140–650 Hz norm
    var padSubNorm: Float           // 66–130 Hz norm
    var widthRatio: Float           // side/mid energy ratio (0...1+)
    var voicedGate: Float           // 0...1 (vocal tonality-ish)
    var kickOnset: Float
    var rhythmOnset: Float
    var kickEnv: Float              // slow kick envelope
    var kickNorm: Float
    var bpm: Double
}

struct StudioAccessoryOutput: Sendable {
    var hiHatShimmer: Float = 0
    var snareFlux: Float = 0
    var cymbalSatinTail: Float = 0
    var stereoWidth: Float = 0
    var harmonicWarmth: Float = 0
    var guitarCrunch: Float = 0
    var orchestralSwell: Float = 0
    var pluckOnset: Float = 0
    var ambientDriftRaw: Float = 0
}

struct StudioAccessoryDSP: Sendable {
    private var prevHat: Float = 0
    private var prevSnap: Float = 0
    private var prevPluck: Float = 0
    private var hatEnv = EnvelopeFollower()
    private var crashEnv = EnvelopeFollower()
    private var widthEnv = EnvelopeFollower()
    private var warmEnv = EnvelopeFollower()
    private var crunchEnv = EnvelopeFollower()
    private var swellEnv = EnvelopeFollower()
    private var padPrev: Float = 0
    private var padRise = EnvelopeFollower()
    private var snareEnv = EnvelopeFollower()
    private var snareCooldownLeft: Float = 0
    private var drumlessTime: Float = 0
    private var padSustainTime: Float = 0
    private var crashPeak: Float = 0

    mutating func reset() {
        prevHat = 0; prevSnap = 0; prevPluck = 0
        hatEnv.reset(); crashEnv.reset(); widthEnv.reset(); warmEnv.reset(); crunchEnv.reset()
        swellEnv.reset(); padRise.reset(); snareEnv.reset()
        snareCooldownLeft = 0
        padPrev = 0; drumlessTime = 0; padSustainTime = 0; crashPeak = 0
    }

    mutating func update(_ i: StudioAccessoryInput) -> StudioAccessoryOutput {
        let dt = i.dt
        var o = StudioAccessoryOutput()
        let kickBusy = i.kickOnset >= 0.28 || i.rhythmOnset >= 0.25 || i.kickEnv >= 0.28

        // #15 Hi-hat/shaker transient flux (feather-light, ducked by kicks/snares)
        let hatFlux = max(0, i.hatBandNorm - prevHat) * (0.010 / dt)
        prevHat = i.hatBandNorm
        let hatTarget = kickBusy ? 0 : min(1, hatFlux * 4.0)
        o.hiHatShimmer = min(1, hatEnv.update(hatTarget, dt: dt, attackTau: 0.004, releaseTau: 0.040))

        // #92 True snare-wire/clap one-shot impulse: body (180–280) AND snap (1.2–4.2k) positive flux,
        // voiced-gated with a strict 75 ms refractory cooldown so snares never smear across 6–8 frames!
        let snapFlux = max(0, i.snapBandNorm - prevSnap) * (0.010 / dt)
        prevSnap = i.snapBandNorm
        snareCooldownLeft = max(0, snareCooldownLeft - dt)
        let vowelGate = 1.0 - min(1.0, i.voicedGate * 0.85)
        let strongSnap = snapFlux > 0.065 && i.snareBodyNorm > 0.14
        let notKickShadow = (i.kickOnset < 0.35) || (snapFlux > 0.16)
        if snareCooldownLeft <= 0 && strongSnap && notKickShadow && vowelGate > 0.25 {
            let snareImpulse = min(1.0, snapFlux * 2.8) * min(1.0, 0.42 + i.snareBodyNorm * 1.05) * vowelGate
            o.snareFlux = snareImpulse
            snareCooldownLeft = 0.075
            _ = snareEnv.update(snareImpulse, dt: dt, attackTau: 0.003, releaseTau: 0.024)
        } else {
            o.snareFlux = 0
            _ = snareEnv.update(0, dt: dt, attackTau: 0.003, releaseTau: 0.024)
        }

        // #122 Cymbal crash satin air-tail: slow release envelope of > 3.5 kHz energy
        if i.crashBandNorm > crashPeak { crashPeak = i.crashBandNorm } else { crashPeak *= vibeDecay(dt, tau: 0.35) }
        let crashTarget = (i.crashBandNorm > 0.30 || crashPeak > 0.35) ? min(1, crashPeak) : 0
        let crash = crashEnv.update(crashTarget, dt: dt, attackTau: 0.020, releaseTau: 0.32)
        o.cymbalSatinTail = kickBusy ? 0 : min(1, crash)

        // #16 Stereo width bloom (slow)
        o.stereoWidth = min(1, widthEnv.update(min(1, i.widthRatio * 1.6), dt: dt, attackTau: 0.25, releaseTau: 0.45))

        // #17 Ballad/acoustic chord warmth: sustained mid chords while drumless for >= 0.4 s
        if i.kickNorm < 0.18 && i.rhythmOnset < 0.2 && i.kickOnset < 0.2 { drumlessTime += dt } else { drumlessTime = 0 }
        let drumless: Float = drumlessTime >= 0.40 ? 1 : 0
        o.harmonicWarmth = min(1, warmEnv.update(min(1, i.chordBandNorm * 1.25) * drumless, dt: dt, attackTau: 0.20, releaseTau: 0.40))

        // #65 guitar crunch (genre gate applied downstream by Vibe Intelligence)
        o.guitarCrunch = min(1, crunchEnv.update(min(1, i.crunchBandNorm * 1.15) * (1.0 - min(1, i.voicedGate * 0.5)), dt: dt, attackTau: 0.02, releaseTau: 0.12))

        // #66 orchestral swell: slow rising 66–130 Hz while drumless
        let rise = max(0, i.padSubNorm - padPrev) * (0.010 / dt)
        padPrev = i.padSubNorm
        let riseSm = padRise.update(min(1, rise * 14), dt: dt, attackTau: 0.15, releaseTau: 0.60)
        o.orchestralSwell = min(1, max(i.padSubNorm * 0.55, riseSm) * drumless * (i.padSubNorm > 0.10 ? 1 : 0))

        // #67 pluck onset: short rise in 140–650 band with little sub energy
        let pluckFlux = max(0, i.pluckBandNorm - prevPluck) * (0.010 / dt)
        prevPluck = i.pluckBandNorm
        o.pluckOnset = min(1, pluckFlux * 3.0) * (1.0 - min(1, i.kickNorm * 1.4))

        // #70 ambient pad sustain (raw; LFO applied by caller after gating)
        if i.padSubNorm > 0.12 && drumless > 0 { padSustainTime += dt } else { padSustainTime = max(0, padSustainTime - dt * 2) }
        o.ambientDriftRaw = padSustainTime > 1.0 ? min(1, i.padSubNorm * 1.4) : 0
        return o
    }
}

// MARK: - Vibrato Tracker (#33/#36)

/// Detects 4.2–7.8 Hz, 15–65 cent pitch oscillation after >= 220 ms of voiced stability.
struct VibratoTracker: Sendable {
    private var meanCents: Float = 0
    private var dev: Float = 0
    private var prevDev: Float = 0
    private var voicedTime: Float = 0
    private var lastUpCross: Double = -1
    private var lastPeriod: Float = 0
    private var periodMatches: Int = 0
    private var peak: Float = 0
    private var amp: Float = 0
    private var locked: Float = 0
    private var wave: Float = 0
    private var phaseAcc: Float = 0
    private var haveMean = false

    mutating func reset() {
        meanCents = 0; dev = 0; prevDev = 0; voicedTime = 0
        lastUpCross = -1; lastPeriod = 0; periodMatches = 0
        peak = 0; amp = 0; locked = 0; wave = 0; phaseAcc = 0; haveMean = false
    }

    /// `pitchHz` = tracked f0, `voiced` from analyzer. Returns vibratoWave in -1...1.
    mutating func update(now: Double, dt: Float, pitchHz: Double, voiced: Bool) -> Float {
        guard voiced, pitchHz > 40 else {
            voicedTime = 0
            haveMean = false
            periodMatches = 0
            locked *= vibeDecay(dt, tau: 0.08)
            wave *= vibeDecay(dt, tau: 0.08)
            return locked < 0.02 ? 0 : wave
        }
        voicedTime += dt
        let cents = Float(1200.0 * log2(pitchHz / 100.0))
        if !haveMean { meanCents = cents; haveMean = true }
        meanCents += (cents - meanCents) * vibeAlpha(dt, tau: 0.35)
        prevDev = dev
        dev = cents - meanCents

        // peak amplitude tracker (cents)
        peak = max(abs(dev), peak * vibeDecay(dt, tau: 0.25))
        amp += (peak - amp) * vibeAlpha(dt, tau: 0.15)

        // upward zero crossings with hysteresis => period
        if prevDev < -2.5 && dev >= -2.5 {
            if lastUpCross > 0 {
                let period = Float(now - lastUpCross)
                if period > 1.0 / 7.8 * 0.9 && period < 1.0 / 4.2 * 1.1 {
                    if lastPeriod > 0, abs(period - lastPeriod) < lastPeriod * 0.28 {
                        periodMatches = min(6, periodMatches + 1)
                    } else {
                        periodMatches = max(0, periodMatches - 1)
                    }
                    lastPeriod = period
                } else {
                    periodMatches = 0
                }
            }
            lastUpCross = now
        }

        let rateOK = lastPeriod > 0 && (1.0 / lastPeriod) >= 4.2 && (1.0 / lastPeriod) <= 7.8
        let ampOK = amp >= 15 && amp <= 65
        let lockTarget: Float = (voicedTime >= 0.220 && periodMatches >= 2 && rateOK && ampOK) ? 1 : 0
        locked += (lockTarget - locked) * vibeAlpha(dt, tau: lockTarget > locked ? 0.06 : 0.10)
        wave = max(-1, min(1, dev / 60.0)) * locked
        return wave
    }
}
