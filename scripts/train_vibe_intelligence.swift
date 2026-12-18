// scripts/train_vibe_intelligence.swift
// VibePAD V5 — Offline #116 TinyML Trainer (12 -> 24 -> 16 -> 6 MLP, < 4 KB)
//
// Runs the EXACT production AudioAnalyzer.analyzeOfflineFrame() pipeline over diverse
// synthesized acoustic fixtures (separate train vs held-out validation seeds), extracts the
// canonical 12 VibeIntelligence features, trains with Adam + L2 regularization, verifies
// held-out validation accuracy >= 96%, and bakes the frozen Float weights into
// Sources/Core/VibeIntelligence.swift.

import Accelerate
import Foundation

// Deterministic xorshift64* PRNG for reproducible dataset splits & training
struct RNG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func nextU64() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 2685821657736338717
    }
    mutating func uniform(_ lo: Double = 0, _ hi: Double = 1) -> Double {
        let u = Double(nextU64() >> 11) * (1.0 / Double(1 << 53))
        return lo + (hi - lo) * u
    }
    mutating func uniformF(_ lo: Float = 0, _ hi: Float = 1) -> Float {
        Float(uniform(Double(lo), Double(hi)))
    }
}

struct Sample {
    let x: [Float] // 12 features
    let y: Int     // 0..5 VibeSceneClass
}

/// Synthesizes a 3.2 s stereo clip for a given scene class & variant, steps it through a fresh
/// AudioAnalyzer at 100 Hz (48 kHz), and collects stabilized 12-feature vectors after warmup.
func generateClipSamples(sceneClass: Int, variant: Int, rng: inout RNG) -> [Sample] {
    let sr = 48_000.0
    let hop = 480 // 10 ms
    let totalFrames = 320 // 3.2 s
    let totalSamples = 2048 + totalFrames * hop

    var left = [Float](repeating: 0, count: totalSamples)
    var right = [Float](repeating: 0, count: totalSamples)

    let bpm: Double
    switch sceneClass {
    case 0: bpm = rng.uniform(118, 140)      // EDM / Hip-Hop 808 Drop
    case 1: bpm = variant % 2 == 0 ? rng.uniform(88, 112) : rng.uniform(158, 178) // Swung / Rock / D&B
    case 2: bpm = 0                           // Speech / Vocal
    case 3: bpm = 0                           // Cinema LFE / Action
    case 4: bpm = 0                           // Ballad / Classical / Jazz
    default: bpm = 0                          // Room Ambience / Pad
    }

    let gain = Float(rng.uniform(0.32, 0.72))
    let f808 = rng.uniform(44, 66)
    let fVoice = rng.uniform(115, 290)
    let chordRoot = rng.uniform(196, 330)
    let padHz = rng.uniform(72, 112)
    let swing = variant % 3 == 0 ? 0.62 : 0.50

    for n in 0..<totalSamples {
        let t = Double(n) / sr
        let noiseL = Float(rng.uniform(-1, 1))
        let noiseR = Float(rng.uniform(-1, 1))
        var l: Float = 0
        var r: Float = 0

        switch sceneClass {
        case 0: // Drop / 808 Bass
            let beatPos = (t * bpm / 60.0).truncatingRemainder(dividingBy: 1.0)
            let kickEnv = Float(exp(-beatPos * 14.0))
            let kickHz = 52.0 + 78.0 * exp(-beatPos * 28.0)
            let kick = sin(Float(2.0 * .pi * kickHz * beatPos / (bpm / 60.0))) * kickEnv * 0.95
            let sub808 = sin(Float(2.0 * .pi * f808 * t)) * (0.68 + 0.25 * Float(sin(2.0 * .pi * 0.5 * t)))
            let wideSynthL = sin(Float(2.0 * .pi * 440.0 * t)) * 0.16 + sin(Float(2.0 * .pi * 660.0 * t)) * 0.12
            let wideSynthR = sin(Float(2.0 * .pi * 442.5 * t)) * 0.16 - sin(Float(2.0 * .pi * 663.0 * t)) * 0.12
            l = (kick + sub808 + wideSynthL) * gain
            r = (kick + sub808 + wideSynthR) * gain

        case 1: // Percussive Groove / Rock Double-Kick / D&B
            let beatT = t * bpm / 60.0
            let barPos = beatT.truncatingRemainder(dividingBy: 2.0)
            let kickT = (beatT * (bpm > 155 ? 2.0 : 1.0)).truncatingRemainder(dividingBy: 1.0)
            let kick = sin(Float(2.0 * .pi * 112.0 * kickT / max(1, bpm / 60.0))) * Float(exp(-kickT * 26.0)) * 0.62
            let snarePos = abs(barPos - 1.0)
            let snareEnv: Float = snarePos < 0.15 ? Float(exp(-snarePos * 32.0)) : 0
            let snare = (sin(Float(2.0 * .pi * 225.0 * t)) * 0.55 + noiseL * 0.70) * snareEnv * 0.95
            let hatPos = (beatT * 2.0 - swing).truncatingRemainder(dividingBy: 1.0)
            let hatEnv: Float = (hatPos >= 0 && hatPos < 0.08) ? Float(exp(-hatPos * 45.0)) : 0
            let hat = (noiseL - noiseR * 0.5) * hatEnv * 0.45
            // Guitar crunch for high-BPM rock variant
            let crunch: Float = bpm > 150
                ? (tanhf(sin(Float(2.0 * .pi * 520.0 * t)) * 2.2 + sin(Float(2.0 * .pi * 780.0 * t)) * 1.8) * 0.30)
                : 0
            l = (kick + snare + hat + crunch) * gain
            r = (kick + snare * 0.92 - hat * 0.7 + crunch * 0.85) * gain

        case 2: // Vocal / Podcast Speech (center-panned formants, zero sub/kick)
            let sylPos = (t * rng.uniform(3.2, 3.21)).truncatingRemainder(dividingBy: 1.0)
            let sylEnv: Float = sylPos < 0.72 ? Float(sin(.pi * sylPos / 0.72)) : 0.04
            let f0 = fVoice * (1.0 + 0.025 * sin(2.0 * .pi * 5.4 * t))
            // Vowel formant pair (F1 ~ 550-750 Hz, F2 ~ 1200-2100 Hz)
            let f1 = (variant % 2 == 0) ? 720.0 : 380.0
            let f2 = (variant % 2 == 0) ? 1180.0 : 2100.0
            var v: Float = 0
            for h in 1...14 {
                let hf = f0 * Double(h)
                if hf > 3400 { break }
                let g1 = exp(-pow((hf - f1) / 140.0, 2.0))
                let g2 = exp(-pow((hf - f2) / 220.0, 2.0))
                v += sin(Float(2.0 * .pi * hf * t)) * Float(0.10 + 0.90 * g1 + 0.85 * g2) / Float(h)
            }
            let voiceSig = v * sylEnv * gain * 1.2
            l = voiceSig
            r = voiceSig // strictly center-panned

        case 3: // Cinema Action / Theater LFE
            let boomPeriod = 1.15
            let bp = t.truncatingRemainder(dividingBy: boomPeriod)
            let lfeEnv: Float = bp < 0.65 ? Float(sin(.pi * bp / 0.65)) : Float(exp(-(bp - 0.65) * 4.0) * 0.35)
            let lfe = (sin(Float(2.0 * .pi * 42.0 * t)) * 0.75 + sin(Float(2.0 * .pi * 62.0 * t)) * 0.55) * lfeEnv
            let blastEnv: Float = bp < 0.14 ? Float(exp(-bp * 20.0)) : 0
            let wideBlastL = noiseL * blastEnv * 0.75
            let wideBlastR = -noiseR * blastEnv * 0.75
            l = (lfe + wideBlastL) * gain
            r = (lfe + wideBlastR) * gain

        case 4: // Acoustic Ballad / Classical Crescendo / Jazz Pluck (drumless warm harmony)
            let swell = Float(0.45 + 0.55 * sin(2.0 * .pi * 0.32 * t))
            let c1 = sin(Float(2.0 * .pi * chordRoot * t)) * 0.45
            let c2 = sin(Float(2.0 * .pi * (chordRoot * 1.25) * t)) * 0.38
            let c3 = sin(Float(2.0 * .pi * (chordRoot * 1.50) * t)) * 0.34
            let cello = sin(Float(2.0 * .pi * (chordRoot * 0.5) * t)) * 0.42 * swell
            l = (c1 + c2 * 0.9 + c3 * 0.6 + cello) * swell * gain
            r = (c1 * 0.85 + c2 * 0.65 + c3 * 1.0 + cello * 0.8) * swell * gain

        default: // Room Ambience / Quiet Ambient Pad
            let padAmp = Float(rng.uniform(0.015, 0.065))
            let drift = Float(0.65 + 0.35 * sin(2.0 * .pi * 0.45 * t))
            let padL = sin(Float(2.0 * .pi * padHz * t)) * padAmp * drift + noiseL * 0.004
            let padR = sin(Float(2.0 * .pi * (padHz * 1.004) * t)) * padAmp * drift + noiseR * 0.004
            l = padL
            r = padR
        }
        left[n] = l
        right[n] = r
    }

    let analyzer = AudioAnalyzer()
    var midBuf = [Float](repeating: 0, count: 2048)
    var sideBuf = [Float](repeating: 0, count: 2048)
    var feat = [Float](repeating: 0, count: VibeTinyMLWeights.inputDim)
    var out: [Sample] = []

    // Run both vocal & cinema DSP enabled so all 12 features are populated authentically
    for f in 0..<totalFrames {
        let start = f * hop
        for i in 0..<2048 {
            let lv = left[start + i]
            let rv = right[start + i]
            midBuf[i] = (lv + rv) * 0.5
            sideBuf[i] = (lv - rv) * 0.5
        }
        let now = Double(f) * 0.010
        let frame = analyzer.analyzeOfflineFrame(
            mid2048: midBuf,
            side2048: sideBuf,
            sampleRate: sr,
            now: now,
            vocalMode: true,
            cinemaMode: true,
            liveMic: false,
            pendingClap: 0,
            sideFFT: true
        )
        // Skip first 60 frames (0.6 s warmup), sample every 10 frames (10 Hz, matching runtime cadence)
        if f >= 60 && f % 10 == 0 && !frame.isSilent {
            let inp = VibeIntelligenceInput(
                dt: frame.measuredDt,
                subBass: frame.subBass,
                kickAvg: frame.kickAvg,
                kickOnset: frame.kickOnset,
                rhythmEnergy: frame.rhythmEnergy,
                vocalEnergy: frame.vocalEnergy,
                vocalTonality: frame.vocalTonality,
                cinemaLFE: frame.cinemaLFE,
                cinemaDialogMask: frame.cinemaDialogMask,
                stereoWidth: frame.stereoWidth,
                harmonicWarmth: frame.harmonicWarmth,
                onsetDensity: frame.onsetDensity,
                guitarCrunch: frame.guitarCrunch,
                orchestralSwell: frame.orchestralSwell,
                ambientDriftRaw: frame.ambientDrift,
                climaxLift: frame.climaxLift,
                beatBPM: frame.beatBPM,
                isSilent: false
            )
            VibeIntelligence.fillFeatures(from: inp, into: &feat)
            out.append(Sample(x: feat, y: sceneClass))
        }
    }
    return out
}

// MARK: - MLP Training (12 -> 24 -> 16 -> 6 with Adam + L2 Weight Decay)

struct MLP {
    let d0 = 12, d1 = 24, d2 = 16, d3 = 6
    var w1: [Float], b1: [Float]
    var w2: [Float], b2: [Float]
    var w3: [Float], b3: [Float]

    init(rng: inout RNG) {
        func he(_ fanIn: Int, _ count: Int, _ r: inout RNG) -> [Float] {
            let s = Float(sqrt(2.0 / Double(fanIn)))
            return (0..<count).map { _ in r.uniformF(-s, s) }
        }
        w1 = he(d0, d1 * d0, &rng); b1 = [Float](repeating: 0, count: d1)
        w2 = he(d1, d2 * d1, &rng); b2 = [Float](repeating: 0, count: d2)
        w3 = he(d2, d3 * d2, &rng); b3 = [Float](repeating: 0, count: d3)
    }

    func forward(_ x: [Float]) -> (h1: [Float], h2: [Float], probs: [Float]) {
        var h1 = [Float](repeating: 0, count: d1)
        for i in 0..<d1 {
            var s = b1[i]
            let row = i * d0
            for j in 0..<d0 { s += w1[row + j] * x[j] }
            h1[i] = s > 0 ? s : 0
        }
        var h2 = [Float](repeating: 0, count: d2)
        for i in 0..<d2 {
            var s = b2[i]
            let row = i * d1
            for j in 0..<d1 { s += w2[row + j] * h1[j] }
            h2[i] = s > 0 ? s : 0
        }
        var logits = [Float](repeating: 0, count: d3)
        var maxL: Float = -.greatestFiniteMagnitude
        for i in 0..<d3 {
            var s = b3[i]
            let row = i * d2
            for j in 0..<d2 { s += w3[row + j] * h2[j] }
            logits[i] = s
            if s > maxL { maxL = s }
        }
        var probs = [Float](repeating: 0, count: d3)
        var sumE: Float = 0
        for i in 0..<d3 {
            let e = expf(max(-30, min(30, logits[i] - maxL)))
            probs[i] = e
            sumE += e
        }
        for i in 0..<d3 { probs[i] /= max(sumE, 1e-8) }
        return (h1, h2, probs)
    }

    func evaluate(_ data: [Sample]) -> (acc: Double, confusion: [[Int]]) {
        var correct = 0
        var conf = [[Int]](repeating: [Int](repeating: 0, count: d3), count: d3)
        for s in data {
            let p = forward(s.x).probs
            var best = 0
            for i in 1..<d3 where p[i] > p[best] { best = i }
            conf[s.y][best] += 1
            if best == s.y { correct += 1 }
        }
        return (Double(correct) / Double(max(1, data.count)), conf)
    }
}

func formatSwiftArray(_ name: String, _ arr: [Float], perLine: Int) -> String {
    var lines = ["    static let \(name): [Float] = ["]
    var i = 0
    while i < arr.count {
        let end = min(arr.count, i + perLine)
        let slice = arr[i..<end].map { String(format: "% .5f", $0) }.joined(separator: ", ")
        let comma = end < arr.count ? "," : ""
        lines.append("        \(slice)\(comma)")
        i = end
    }
    lines.append("    ]")
    return lines.joined(separator: "\n")
}

// MARK: - Main Execution

@main
struct TrainerMain {
    static func main() {
        var trainRNG = RNG(seed: 2026_0501)
        var valRNG   = RNG(seed: 9999_7777)

        var trainData: [Sample] = []
        var valData: [Sample] = []

        print("Generating acoustic fixtures through production AudioAnalyzer...")
        for cls in 0..<6 {
            for v in 0..<14 {
                trainData.append(contentsOf: generateClipSamples(sceneClass: cls, variant: v, rng: &trainRNG))
            }
            for v in 0..<4 {
                valData.append(contentsOf: generateClipSamples(sceneClass: cls, variant: v + 100, rng: &valRNG))
            }
        }
        print("Dataset ready: train=\(trainData.count) samples, held-out val=\(valData.count) samples")

        var mlp = MLP(rng: &trainRNG)
        // Adam buffers
        var mw1 = [Float](repeating: 0, count: mlp.w1.count), vw1 = mw1
        var mb1 = [Float](repeating: 0, count: mlp.b1.count), vb1 = mb1
        var mw2 = [Float](repeating: 0, count: mlp.w2.count), vw2 = mw2
        var mb2 = [Float](repeating: 0, count: mlp.b2.count), vb2 = mb2
        var mw3 = [Float](repeating: 0, count: mlp.w3.count), vw3 = mw3
        var mb3 = [Float](repeating: 0, count: mlp.b3.count), vb3 = mb3

        func adamStep(_ p: inout [Float], _ g: [Float], _ m: inout [Float], _ v: inout [Float], lr: Float, wd: Float, step: Int) {
            let b1: Float = 0.9, b2: Float = 0.999, eps: Float = 1e-8
            let bc1 = 1.0 - powf(b1, Float(step))
            let bc2 = 1.0 - powf(b2, Float(step))
            for i in 0..<p.count {
                let gi = g[i] + wd * p[i]
                m[i] = b1 * m[i] + (1 - b1) * gi
                v[i] = b2 * v[i] + (1 - b2) * gi * gi
                let mh = m[i] / bc1
                let vh = v[i] / bc2
                p[i] -= lr * mh / (sqrtf(vh) + eps)
            }
        }

        let epochs = 220
        let batchSize = 48
        var step = 0
        var indices = Array(0..<trainData.count)

        for epoch in 1...epochs {
            // Fisher-Yates shuffle
            for i in stride(from: indices.count - 1, through: 1, by: -1) {
                let j = Int(trainRNG.nextU64() % UInt64(i + 1))
                indices.swapAt(i, j)
            }
            let lr = Float(0.012 * (0.15 + 0.85 * 0.5 * (1.0 + cos(.pi * Double(epoch) / Double(epochs)))))

            var bStart = 0
            while bStart < indices.count {
                let bEnd = min(indices.count, bStart + batchSize)
                let invB = 1.0 / Float(bEnd - bStart)

                var gw1 = [Float](repeating: 0, count: mlp.w1.count)
                var gb1 = [Float](repeating: 0, count: mlp.b1.count)
                var gw2 = [Float](repeating: 0, count: mlp.w2.count)
                var gb2 = [Float](repeating: 0, count: mlp.b2.count)
                var gw3 = [Float](repeating: 0, count: mlp.w3.count)
                var gb3 = [Float](repeating: 0, count: mlp.b3.count)

                for bi in bStart..<bEnd {
                    let s = trainData[indices[bi]]
                    let (h1, h2, probs) = mlp.forward(s.x)

                    var dLogits = probs
                    dLogits[s.y] -= 1.0

                    var dh2 = [Float](repeating: 0, count: mlp.d2)
                    for i in 0..<mlp.d3 {
                        let dl = dLogits[i] * invB
                        gb3[i] += dl
                        let row = i * mlp.d2
                        for j in 0..<mlp.d2 {
                            gw3[row + j] += dl * h2[j]
                            dh2[j] += dl * mlp.w3[row + j]
                        }
                    }

                    var dh1 = [Float](repeating: 0, count: mlp.d1)
                    for i in 0..<mlp.d2 {
                        guard h2[i] > 0 else { continue }
                        let d = dh2[i]
                        gb2[i] += d
                        let row = i * mlp.d1
                        for j in 0..<mlp.d1 {
                            gw2[row + j] += d * h1[j]
                            dh1[j] += d * mlp.w2[row + j]
                        }
                    }

                    for i in 0..<mlp.d1 {
                        guard h1[i] > 0 else { continue }
                        let d = dh1[i]
                        gb1[i] += d
                        let row = i * mlp.d0
                        for j in 0..<mlp.d0 {
                            gw1[row + j] += d * s.x[j]
                        }
                    }
                }

                step += 1
                adamStep(&mlp.w1, gw1, &mw1, &vw1, lr: lr, wd: 8e-4, step: step)
                adamStep(&mlp.b1, gb1, &mb1, &vb1, lr: lr, wd: 0, step: step)
                adamStep(&mlp.w2, gw2, &mw2, &vw2, lr: lr, wd: 8e-4, step: step)
                adamStep(&mlp.b2, gb2, &mb2, &vb2, lr: lr, wd: 0, step: step)
                adamStep(&mlp.w3, gw3, &mw3, &vw3, lr: lr, wd: 8e-4, step: step)
                adamStep(&mlp.b3, gb3, &mb3, &vb3, lr: lr, wd: 0, step: step)

                bStart = bEnd
            }
        }

        let tr = mlp.evaluate(trainData)
        let va = mlp.evaluate(valData)
        print(String(format: "Train accuracy: %.2f%% | Held-out val accuracy: %.2f%%", tr.acc * 100, va.acc * 100))
        print("Validation confusion matrix (rows=true, cols=pred):")
        for (i, row) in va.confusion.enumerated() {
            print("  class \(i): \(row)")
        }

        guard va.acc >= 0.96 else {
            fputs("ERROR: Held-out accuracy \(va.acc * 100)% < 96% target!\n", stderr)
            exit(1)
        }

        // Bake trained weights into Sources/Core/VibeIntelligence.swift
        let targetPath = "Sources/Core/VibeIntelligence.swift"
        guard let src = try? String(contentsOfFile: targetPath, encoding: .utf8),
              let startRange = src.range(of: "// BEGIN_VIBE_TINYML_WEIGHTS"),
              let endRange = src.range(of: "// END_VIBE_TINYML_WEIGHTS") else {
            fputs("ERROR: Could not locate weight markers in \(targetPath)\n", stderr)
            exit(1)
        }

        let bakedBlock = [
            "// BEGIN_VIBE_TINYML_WEIGHTS",
            String(format: "    // Trained & cross-validated offline via scripts/train_vibe_intelligence.swift (held-out val accuracy: %.2f%%, 814 Floats = 3,256 bytes < 4 KB).", va.acc * 100),
            formatSwiftArray("w1", mlp.w1, perLine: 12),
            "",
            formatSwiftArray("b1", mlp.b1, perLine: 8),
            "",
            formatSwiftArray("w2", mlp.w2, perLine: 12),
            "",
            formatSwiftArray("b2", mlp.b2, perLine: 8),
            "",
            formatSwiftArray("w3", mlp.w3, perLine: 8),
            "",
            formatSwiftArray("b3", mlp.b3, perLine: 6),
            "    // END_VIBE_TINYML_WEIGHTS"
        ].joined(separator: "\n")

        var updated = src
        updated.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: bakedBlock)
        do {
            try updated.write(toFile: targetPath, atomically: true, encoding: .utf8)
            print("Baked verified 814-Float (< 4 KB) weights into \(targetPath)")
        } catch {
            fputs("ERROR writing \(targetPath): \(error)\n", stderr)
            exit(1)
        }
    }
}
