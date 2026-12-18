// AudioAnalyzer.swift
// VibePAD V5 — Single-Pass 100 Hz CoreAudio + vDSP Acoustic & Scene Engine
//
// Powers BOTH VibeEngine (Force Touch trackpad) and VibeLightEngine (keyboard backlight) from
// ONE shared 100 Hz DSP pass — zero duplicate audio taps, zero hot-path heap allocations:
// - AA-1: > 64 kHz 2:1 / 4:1 zero-alloc decimation to ~44.1/48 kHz + dynamic binRange(210, 4030)
// - AA-2: Float32, Int16 & Int32 Live Mic PCM decoding
// - AA-3: Atomic liveMicRequestGeneration race guard on async mic permission
// - AA-4 & #93: Exact measured-dt continuous-time filters (exp(-dt/tau)) + dual-stage post-drop AGC
// - Section 3.0.B: Vectorized vDSP ring buffer, vDSP_sve power-band sums, Side-FFT elision,
//   TactileFrame.emptySpectrum (0 allocs when popover closed)
// - #100 Fast 10.7 ms (512-pt) transient window, #94 Phase-Vocoder < 1.5 Hz 808 pitch,
//   #78 Sub-Bass Tightness, #92 Snare-Wire/Clap Flux, #95/#96 Velvet Voice 75–680 Hz + Synth Reject,
//   #102/#103 Cinema Action + P/B Plosive Rejection, #106/#107/#35/#121/#124 Live Mic V5,
//   #2 Fade-Out Outro Hysteresis, BeatGridTracker (#18/#32/#75), DropAndDynamicsTracker (#29/#55/#120),
//   StudioAccessoryDSP (#15/#16/#17/#65–#70/#122), VibratoTracker (#33/#36), VibeIntelligence (#116).

import Accelerate
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import QuartzCore

// MARK: - PCM Sample Format (AA-2)

enum PCMInputFormat: Sendable, Equatable {
    case float32
    case int16
    case int32
}

// MARK: - Zero-Allocation 3-Frame Median Filter

private struct Median3 {
    private var a: Double
    private var b: Double
    private var c: Double

    init(_ initial: Double) {
        self.a = initial; self.b = initial; self.c = initial
    }

    mutating func reset(_ value: Double) {
        a = value; b = value; c = value
    }

    mutating func push(_ x: Double) -> Double {
        a = b; b = c; c = x
        return max(min(a, b), min(max(a, b), c))
    }
}

// MARK: - Vectorized Lock-Free Stereo Mid/Side Ring Buffer (Zero Allocations in IOProc)

private final class StereoMidSideRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private var midStorage: [Float]
    private var sideStorage: [Float]
    private var scratchL: [Float]
    private var scratchR: [Float]
    private var scratchMid: [Float]
    private var scratchSide: [Float]
    private var writeIndex: Int = 0
    private var lock = os_unfair_lock()

    private static let chunkCap = 4096

    init(powerOfTwoCapacity: Int) {
        self.capacity = powerOfTwoCapacity
        self.mask = powerOfTwoCapacity - 1
        self.midStorage = [Float](repeating: 0, count: powerOfTwoCapacity)
        self.sideStorage = [Float](repeating: 0, count: powerOfTwoCapacity)
        self.scratchL = [Float](repeating: 0, count: Self.chunkCap)
        self.scratchR = [Float](repeating: 0, count: Self.chunkCap)
        self.scratchMid = [Float](repeating: 0, count: Self.chunkCap)
        self.scratchSide = [Float](repeating: 0, count: Self.chunkCap)
    }

    /// Scrubs non-finite samples and clips in place, then writes `count` samples with optional `decim` (1, 2, 4).
    @discardableResult
    func pushMono(samples: UnsafePointer<Float>, count: Int, decim: Int = 1) -> Float {
        guard count > 0 else { return 0 }
        let d = max(1, min(4, decim))
        var totalSumSq: Float = 0
        var totalFrames = 0

        os_unfair_lock_lock(&lock)
        var offset = 0
        while offset < count {
            let take = min(Self.chunkCap, count - offset)
            for i in 0..<take {
                let raw = samples[offset + i]
                scratchL[i] = raw.isFinite ? raw : 0
            }
            var lo: Float = -4.0
            var hi: Float = 4.0
            vDSP_vclip(scratchL, 1, &lo, &hi, &scratchMid, 1, vDSP_Length(take))

            var chunkSq: Float = 0
            vDSP_svesq(scratchMid, 1, &chunkSq, vDSP_Length(take))
            totalSumSq += chunkSq
            totalFrames += take

            writeDecimatedLocked(midCount: take, includeSide: false, decim: d)
            offset += take
        }
        os_unfair_lock_unlock(&lock)

        let rms = sqrtf(totalSumSq / Float(max(1, totalFrames)))
        return rms.isFinite ? rms : 0
    }

    @discardableResult
    func pushInterleaved(samples: UnsafePointer<Float>, frames: Int, channels: Int, decim: Int = 1) -> Float {
        guard frames > 0, channels > 0 else { return 0 }
        if channels == 1 {
            return pushMono(samples: samples, count: frames, decim: decim)
        }
        let d = max(1, min(4, decim))
        var totalSumSq: Float = 0
        var totalFrames = 0

        os_unfair_lock_lock(&lock)
        var offset = 0
        while offset < frames {
            let take = min(Self.chunkCap, frames - offset)
            for f in 0..<take {
                let base = (offset + f) * channels
                let rawL = samples[base]
                let rawR = samples[base + 1]
                scratchL[f] = rawL.isFinite ? rawL : 0
                scratchR[f] = rawR.isFinite ? rawR : 0
            }
            var lo: Float = -4.0
            var hi: Float = 4.0
            vDSP_vclip(scratchL, 1, &lo, &hi, &scratchL, 1, vDSP_Length(take))
            vDSP_vclip(scratchR, 1, &lo, &hi, &scratchR, 1, vDSP_Length(take))

            var sqL: Float = 0
            var sqR: Float = 0
            vDSP_svesq(scratchL, 1, &sqL, vDSP_Length(take))
            vDSP_svesq(scratchR, 1, &sqR, vDSP_Length(take))
            totalSumSq += (sqL + sqR) * 0.5
            totalFrames += take

            var half: Float = 0.5
            vDSP_vasm(scratchL, 1, scratchR, 1, &half, &scratchMid, 1, vDSP_Length(take))
            vDSP_vsub(scratchR, 1, scratchL, 1, &scratchSide, 1, vDSP_Length(take))
            vDSP_vsmul(scratchSide, 1, &half, &scratchSide, 1, vDSP_Length(take))

            writeDecimatedLocked(midCount: take, includeSide: true, decim: d)
            offset += take
        }
        os_unfair_lock_unlock(&lock)

        let rms = sqrtf(totalSumSq / Float(max(1, totalFrames)))
        return rms.isFinite ? rms : 0
    }

    @discardableResult
    func pushNonInterleavedStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, decim: Int = 1) -> Float {
        guard frames > 0 else { return 0 }
        let d = max(1, min(4, decim))
        var totalSumSq: Float = 0
        var totalFrames = 0

        os_unfair_lock_lock(&lock)
        var offset = 0
        while offset < frames {
            let take = min(Self.chunkCap, frames - offset)
            for f in 0..<take {
                let rawL = left[offset + f]
                let rawR = right[offset + f]
                scratchL[f] = rawL.isFinite ? rawL : 0
                scratchR[f] = rawR.isFinite ? rawR : 0
            }
            var lo: Float = -4.0
            var hi: Float = 4.0
            vDSP_vclip(scratchL, 1, &lo, &hi, &scratchL, 1, vDSP_Length(take))
            vDSP_vclip(scratchR, 1, &lo, &hi, &scratchR, 1, vDSP_Length(take))

            var sqL: Float = 0
            var sqR: Float = 0
            vDSP_svesq(scratchL, 1, &sqL, vDSP_Length(take))
            vDSP_svesq(scratchR, 1, &sqR, vDSP_Length(take))
            totalSumSq += (sqL + sqR) * 0.5
            totalFrames += take

            var half: Float = 0.5
            vDSP_vasm(scratchL, 1, scratchR, 1, &half, &scratchMid, 1, vDSP_Length(take))
            vDSP_vsub(scratchR, 1, scratchL, 1, &scratchSide, 1, vDSP_Length(take))
            vDSP_vsmul(scratchSide, 1, &half, &scratchSide, 1, vDSP_Length(take))

            writeDecimatedLocked(midCount: take, includeSide: true, decim: d)
            offset += take
        }
        os_unfair_lock_unlock(&lock)

        let rms = sqrtf(totalSumSq / Float(max(1, totalFrames)))
        return rms.isFinite ? rms : 0
    }

    private func writeDecimatedLocked(midCount: Int, includeSide: Bool, decim: Int) {
        var idx = writeIndex
        if decim == 1 {
            if includeSide {
                for i in 0..<midCount {
                    let pos = idx & mask
                    midStorage[pos] = scratchMid[i]
                    sideStorage[pos] = scratchSide[i]
                    idx += 1
                }
            } else {
                for i in 0..<midCount {
                    let pos = idx & mask
                    midStorage[pos] = scratchMid[i]
                    sideStorage[pos] = 0
                    idx += 1
                }
            }
        } else {
            let invD = 1.0 / Float(decim)
            let outCount = midCount / decim
            if includeSide {
                for o in 0..<outCount {
                    let base = o * decim
                    var mAcc: Float = 0
                    var sAcc: Float = 0
                    for k in 0..<decim {
                        mAcc += scratchMid[base + k]
                        sAcc += scratchSide[base + k]
                    }
                    let pos = idx & mask
                    midStorage[pos] = mAcc * invD
                    sideStorage[pos] = sAcc * invD
                    idx += 1
                }
            } else {
                for o in 0..<outCount {
                    let base = o * decim
                    var mAcc: Float = 0
                    for k in 0..<decim { mAcc += scratchMid[base + k] }
                    let pos = idx & mask
                    midStorage[pos] = mAcc * invD
                    sideStorage[pos] = 0
                    idx += 1
                }
            }
        }
        writeIndex = idx
    }

    func copyLatest(count: Int, midDest: inout [Float], sideDest: inout [Float], includeSide: Bool) {
        guard count <= capacity, midDest.count >= count else { return }
        os_unfair_lock_lock(&lock)
        let start = (writeIndex - count) & mask
        let firstChunk = min(count, capacity - start)
        let secondChunk = count - firstChunk

        midStorage.withUnsafeBufferPointer { src in
            midDest.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: src.baseAddress!.advanced(by: start), count: firstChunk)
                if secondChunk > 0 {
                    dst.baseAddress!.advanced(by: firstChunk).update(from: src.baseAddress!, count: secondChunk)
                }
            }
        }
        if includeSide && sideDest.count >= count {
            sideStorage.withUnsafeBufferPointer { src in
                sideDest.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.baseAddress!.advanced(by: start), count: firstChunk)
                    if secondChunk > 0 {
                        dst.baseAddress!.advanced(by: firstChunk).update(from: src.baseAddress!, count: secondChunk)
                    }
                }
            }
        }
        os_unfair_lock_unlock(&lock)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        midStorage.withUnsafeMutableBufferPointer { ptr in
            var z: Float = 0
            vDSP_vfill(&z, ptr.baseAddress!, 1, vDSP_Length(capacity))
        }
        sideStorage.withUnsafeMutableBufferPointer { ptr in
            var z: Float = 0
            vDSP_vfill(&z, ptr.baseAddress!, 1, vDSP_Length(capacity))
        }
        writeIndex = 0
        os_unfair_lock_unlock(&lock)
    }
}

// MARK: - System Audio Analyzer & V5 Single-Pass DSP Engine

final class AudioAnalyzer: @unchecked Sendable {

    // Callbacks
    var onTactileFrame: (@Sendable (TactileFrame) -> Void)?
    var onStateChange: (@Sendable (CaptureState) -> Void)?

    /// Optional VibeLink reference for #107 Taptic chassis self-echo blanking.
    weak var vibeLink: VibeLinkCoordinator?

    // Core Audio Tap & Aggregate Device handles (System Audio mode)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var rawSampleRate: Double = 48_000.0
    private var decimationFactor: Int = 1
    private var sampleRate: Double = 48_000.0
    private var inputPCMFormat: PCMInputFormat = .float32
    private var usesFallbackOutputSubdevice: Bool = false
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var currentTargetProcessIDs: [AudioObjectID]?
    private var currentTapLabel: String = "VibePAD System Audio Tap"

    // Live Mic Core Audio Input handles
    private var liveMicMode: Bool = false
    private var micDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var micIOProcID: AudioDeviceIOProcID?
    private var defaultInputListenerBlock: AudioObjectPropertyListenerBlock?
    private var micCalibrationEndTime: CFTimeInterval = 0
    private var micCalibrationSumRMS: Float = 0
    private var micCalibrationCount: Int = 0
    private var micNoiseFloorRMS: Float = 0.0012
    private var micMinFloorWindow: Float = 0.08
    private var micMinFloorTimer: Float = 0
    private var micSmoothRMS: Float = 0.002
    private var prevMicBroadband: Float = 0
    private var lastClapOnsetTime: CFTimeInterval = 0
    private var pendingMicClapStrength: Float = 0

    // Preallocated IOProc PCM decode scratch (AA-2, zero heap allocs on real-time audio thread)
    private var pcmDecodeScratch: [Float] = [Float](repeating: 0, count: 16_384)
    private var pcmDecodeScratchR: [Float] = [Float](repeating: 0, count: 8_192)

    // Dual/Triple-resolution FFT geometry (zero allocations per tick):
    // - 2048-pt (42.6 ms, 23.4 Hz/bin): sub-bass + Phase-Vocoder < 1.5 Hz 808 pitch + fine vocal comb
    // - 1024-pt (21.3 ms, 46.9 Hz/bin): crisp phoneme LPC & sibilance timing
    // - 512-pt  (10.7 ms, 93.8 Hz/bin): #100 ultra-low-lag kick/snare/clap transient window
    private let fftSize = 2048
    private let log2N: vDSP_Length = 11
    private let vocalFFTSize = 1024
    private let log2VocalN: vDSP_Length = 10
    private let fastFFTSize = 512
    private let log2FastN: vDSP_Length = 9
    private let acfFFTSize = 256
    private let log2AcfN: vDSP_Length = 8
    private let evalFFTSize = 512
    private let log2EvalN: vDSP_Length = 9
    private let lpcOrder = 14

    private let ringBuffer = StereoMidSideRingBuffer(powerOfTwoCapacity: 16_384)
    private let dspQueue = DispatchQueue(label: "com.vibepad.dsp", qos: .userInteractive)
    private var tickTimer: DispatchSourceTimer?

    // Shared atomic state (protected by stateLock)
    private var stateLock = os_unfair_lock()
    private var isRunning: Bool = false
    private var isSleeping: Bool = false
    private var liveMicRequestGeneration: UInt64 = 0 // AA-3 race guard
    private var vocalModeEnabled: Bool = false
    private var cinemaModeEnabled: Bool = false
    private var sideFFTEnabled: Bool = true
    private var ringtoneModeEnabled: Bool = false
    private var liveMicFilterMode: LiveMicFilterMode = .musicAndClaps
    private var spectrumEnabled: Bool = false
    private var visualMode: DSPVisualMode = .bass
    private var lastNonSilentTime: CFTimeInterval = 0
    private var latestInputRMS: Float = 0
    private var outroBelowReleaseTime: Float = 0 // #2 Fade-Out Outro Hysteresis
    private let wakeThresholdRMS: Float = 0.0016
    private let silenceThresholdRMS: Float = 0.0012
    private let releaseThresholdRMS: Float = 0.00095
    private let silenceSleepDelay: CFTimeInterval = 2.5

    // Preallocated vDSP FFT & Hybrid Harmonic-Comb / LPC buffers
    private var fftSetup2048: FFTSetup?
    private var fftSetup1024: FFTSetup?
    private var fftSetup512: FFTSetup?
    private var fftSetup256: FFTSetup?

    private var hann2048: [Float]
    private var hann1024: [Float]
    private var hann512: [Float]
    private var timeBuffer: [Float]
    private var sideTimeBuffer: [Float]
    private var windowed2048: [Float]
    private var windowed1024: [Float]
    private var windowed512: [Float]
    private var real2048: [Float]
    private var imag2048: [Float]
    private var power2048: [Float]
    private var magnitudes: [Float]
    private var sidePower2048: [Float]
    private var sideMagnitudes: [Float]

    // #100 Fast 512-pt (10.7 ms) transient buffers
    private var fastReal512: [Float]
    private var fastImag512: [Float]
    private var fastPower512: [Float]

    // #94 Phase-Vocoder low-bin previous phases (bins 0..<16 covering 0..375 Hz)
    private var prevLowPhase: [Double] = [Double](repeating: 0, count: 16)
    private var hasPrevLowPhase: Bool = false
    private var prevPeak808Bin: Int = -1
    private var smooth808Hz: Double = 78.0
    private var prev808RawHz: Double = 78.0
    private var logDrumGlideHzOut: Double = 0
    private var prevBrickwallCentroid: Double = 900.0
    private var ambientLFOPhase: Double = 0

    // 1024-pt (21.3 ms) sharp phoneme Mid/Side buffers
    private var real1024: [Float]
    private var imag1024: [Float]
    private var vocalMidMag1024: [Float]
    private var vocalSideMag1024: [Float]
    private var centerVocalFine: [Float]
    private var centerVocalPhoneme: [Float]

    // 512-pt Boersma Pitch ACF + 256-pt Phoneme LPC + Harmonic-Comb Fusion buffers
    private var acfReal512: [Float]
    private var acfImag512: [Float]
    private var pitchACF512: [Float]
    private var acfReal256: [Float]
    private var acfImag256: [Float]
    private var lpcACF: [Float]
    private var lpcR: [Double]
    private var lpcA: [Double]
    private var lpcNextA: [Double]
    private var evalReal512: [Float]
    private var evalImag512: [Float]
    private var lpcAPad512: [Float]
    private var lpcMagSq512: [Float]
    private var lpcEnvelope: [Float]
    private var harmonicEnvelope: [Float]
    private var fusedFormantEnvelope: [Float]
    private var peakFreqs: [Double]
    private var peakAmps: [Float]
    private var peakSharps: [Float]

    // Zero-lag 3-frame median filters
    private var medF0 = Median3(165.0)
    private var medF1 = Median3(500.0)
    private var medF2 = Median3(1550.0)
    private var medF3 = Median3(2650.0)
    private var wasVoicedPrev: Bool = false

    // Adaptive AGC & onset detection state (dspQueue only, all dt-invariant #93)
    private var lastTickTimestamp: CFTimeInterval = -1
    private var fastAGCUntilTime: CFTimeInterval = -1 // #101 track transition fast AGC
    private var agcPeak: Float = 0.04
    private var quietPostDropElapsed: Float = 0.0
    private var vocalAgcPeak: Float = 0.018
    private var cinemaAgcPeak: Float = 0.055
    private var ringtoneAgcPeak: Float = 0.025
    private var subAvg: Float = 0.001
    private var kickAvg: Float = 0.001
    private var rhythmAvg: Float = 0.001
    private var vocalAvg: Float = 0.001
    private var cinemaImpactAvg: Float = 0.002
    private var cinemaBroadbandPrev: Float = 0
    private var ringtoneAvg: Float = 0.001
    private var prevKickVal: Float = 0
    private var prevFastKickVal: Float = 0
    private var prevRhythmVal: Float = 0
    private var prevVocalVal: Float = 0
    private var prevConsonantVal: Float = 0
    private var prevCinemaImpact: Float = 0
    private var prevRingtoneVal: Float = 0
    private var lastKickOnsetTime: CFTimeInterval = 0
    private var lastRhythmOnsetTime: CFTimeInterval = 0
    private var lastSyllableOnsetTime: CFTimeInterval = 0
    private var lastVoicedVocalTime: CFTimeInterval = 0
    private var lastCinemaImpactTime: CFTimeInterval = 0
    private var lastRingtoneOnsetTime: CFTimeInterval = 0
    private var smoothDialogGate: Float = 0.0
    private var plosiveHoldTime: Float = 0.0 // #103 P/B plosive duration discriminator
    private var smoothCentroidHz: Double = 78.0
    private var trackedF0: Double = 165.0
    private var trackedF1: Double = 500.0
    private var trackedF2: Double = 1550.0
    private var trackedF3: Double = 2650.0
    private var smoothRingtoneCentroid: Float = 0.5
    private var visualBars: [Float] = Array(repeating: 0, count: 21)

    // Drop-Bloom & Mid-Harmony state (AA-4 improved warmup & dual-stage AGC)
    private var midAgcPeak: Float = 0.025
    private var shortDropEnergy: Float = 0.0
    private var longDropBaseline: Float = 0.12
    private var dropBloomValue: Float = 0.0
    private var dropWarmupFrames: Int = 0
    private var lastDropBloomTime: CFTimeInterval = 0

    // V5 Integrated DSP Modules (Zero-Allocation Value Types, dspQueue only)
    private var beatGrid = BeatGridTracker()
    private var dropDynamics = DropAndDynamicsTracker()
    private var studioDSP = StudioAccessoryDSP()
    private var vibratoTracker = VibratoTracker()
    private var intelligence = VibeIntelligence()

    // Real AudioAnalyzer + TinyML runtime telemetry (updated on dspQueue, read under stateLock)
    private var avgDSPComputeMs: Double = 0
    private var latestAudioTelemetry = AudioAnalyzerTelemetry()

    init() {
        let half2048 = fftSize / 2
        let half1024 = vocalFFTSize / 2
        let half512  = evalFFTSize / 2
        let half256  = acfFFTSize / 2

        self.fftSetup2048         = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2))
        self.fftSetup1024         = vDSP_create_fftsetup(log2VocalN, FFTRadix(kFFTRadix2))
        self.fftSetup512          = vDSP_create_fftsetup(log2EvalN, FFTRadix(kFFTRadix2))
        self.fftSetup256          = vDSP_create_fftsetup(log2AcfN, FFTRadix(kFFTRadix2))

        self.hann2048             = [Float](repeating: 0, count: fftSize)
        self.hann1024             = [Float](repeating: 0, count: vocalFFTSize)
        self.hann512              = [Float](repeating: 0, count: fastFFTSize)
        self.timeBuffer           = [Float](repeating: 0, count: fftSize)
        self.sideTimeBuffer       = [Float](repeating: 0, count: fftSize)
        self.windowed2048         = [Float](repeating: 0, count: fftSize)
        self.windowed1024         = [Float](repeating: 0, count: vocalFFTSize)
        self.windowed512          = [Float](repeating: 0, count: fastFFTSize)
        self.real2048             = [Float](repeating: 0, count: half2048)
        self.imag2048             = [Float](repeating: 0, count: half2048)
        self.power2048            = [Float](repeating: 0, count: half2048)
        self.magnitudes           = [Float](repeating: 0, count: half2048)
        self.sidePower2048        = [Float](repeating: 0, count: half2048)
        self.sideMagnitudes       = [Float](repeating: 0, count: half2048)

        self.fastReal512          = [Float](repeating: 0, count: half512)
        self.fastImag512          = [Float](repeating: 0, count: half512)
        self.fastPower512         = [Float](repeating: 0, count: half512)

        self.real1024             = [Float](repeating: 0, count: half1024)
        self.imag1024             = [Float](repeating: 0, count: half1024)
        self.vocalMidMag1024      = [Float](repeating: 0, count: half1024)
        self.vocalSideMag1024     = [Float](repeating: 0, count: half1024)
        self.centerVocalFine      = [Float](repeating: 0, count: half512)
        self.centerVocalPhoneme   = [Float](repeating: 0, count: half256)

        self.acfReal512           = [Float](repeating: 0, count: half512)
        self.acfImag512           = [Float](repeating: 0, count: half512)
        self.pitchACF512          = [Float](repeating: 0, count: evalFFTSize)
        self.acfReal256           = [Float](repeating: 0, count: half256)
        self.acfImag256           = [Float](repeating: 0, count: half256)
        self.lpcACF               = [Float](repeating: 0, count: acfFFTSize)
        self.lpcR                 = [Double](repeating: 0, count: lpcOrder + 1)
        self.lpcA                 = [Double](repeating: 0, count: lpcOrder + 1)
        self.lpcNextA             = [Double](repeating: 0, count: lpcOrder + 1)
        self.evalReal512          = [Float](repeating: 0, count: half512)
        self.evalImag512          = [Float](repeating: 0, count: half512)
        self.lpcAPad512           = [Float](repeating: 0, count: evalFFTSize)
        self.lpcMagSq512          = [Float](repeating: 0, count: half512)
        self.lpcEnvelope          = [Float](repeating: 0, count: half512)
        self.harmonicEnvelope     = [Float](repeating: 0, count: half512)
        self.fusedFormantEnvelope = [Float](repeating: 0, count: half512)
        self.peakFreqs            = [Double](repeating: 0, count: 16)
        self.peakAmps             = [Float](repeating: 0, count: 16)
        self.peakSharps           = [Float](repeating: 0, count: 16)

        vDSP_hann_window(&hann2048, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        vDSP_hann_window(&hann1024, vDSP_Length(vocalFFTSize), Int32(vDSP_HANN_NORM))
        vDSP_hann_window(&hann512, vDSP_Length(fastFFTSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        stop()
        if let s = fftSetup2048 { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup1024 { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup512  { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup256  { vDSP_destroy_fftsetup(s) }
    }

    // MARK: - Sample-Rate Decimation & PCM Decode Helpers (AA-1, AA-2)

    static func decimationFactor(for sampleRate: Double) -> Int {
        guard sampleRate.isFinite else { return 1 }
        if sampleRate > 128_000.0 { return 4 }
        if sampleRate > 64_000.0  { return 2 }
        return 1
    }

    /// Decodes Float32, signed Int16, or signed Int32 PCM buffers into normalized `[-4, 4]` Float samples
    /// with zero heap allocations (AA-2).
    static func decodePCMToFloat(
        rawData: UnsafeRawPointer,
        byteSize: Int,
        format: PCMInputFormat,
        dest: inout [Float]
    ) -> Int {
        guard byteSize > 0, !dest.isEmpty else { return 0 }
        switch format {
        case .float32:
            let count = min(dest.count, byteSize / MemoryLayout<Float>.size)
            guard count > 0 else { return 0 }
            let ptr = rawData.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                let v = ptr[i]
                dest[i] = v.isFinite ? max(-4.0, min(4.0, v)) : 0
            }
            return count

        case .int16:
            let count = min(dest.count, byteSize / MemoryLayout<Int16>.size)
            guard count > 0 else { return 0 }
            let ptr = rawData.assumingMemoryBound(to: Int16.self)
            dest.withUnsafeMutableBufferPointer { dst in
                vDSP_vflt16(ptr, 1, dst.baseAddress!, 1, vDSP_Length(count))
                var scale: Float = 1.0 / 32768.0
                vDSP_vsmul(dst.baseAddress!, 1, &scale, dst.baseAddress!, 1, vDSP_Length(count))
            }
            return count

        case .int32:
            let count = min(dest.count, byteSize / MemoryLayout<Int32>.size)
            guard count > 0 else { return 0 }
            let ptr = rawData.assumingMemoryBound(to: Int32.self)
            dest.withUnsafeMutableBufferPointer { dst in
                vDSP_vflt32(ptr, 1, dst.baseAddress!, 1, vDSP_Length(count))
                var scale: Float = 1.0 / 2147483648.0
                vDSP_vsmul(dst.baseAddress!, 1, &scale, dst.baseAddress!, 1, vDSP_Length(count))
            }
            return count
        }
    }

    // MARK: - Configuration & Lifecycle

    func configure(
        vocalEnabled: Bool,
        cinemaEnabled: Bool = false,
        ringtoneMode: Bool = false,
        sideFFTEnabled: Bool = true,
        liveMicFilter: LiveMicFilterMode = .musicAndClaps,
        visualMode: DSPVisualMode
    ) {
        os_unfair_lock_lock(&stateLock)
        self.vocalModeEnabled = vocalEnabled
        self.cinemaModeEnabled = cinemaEnabled
        self.ringtoneModeEnabled = ringtoneMode
        self.sideFFTEnabled = sideFFTEnabled || vocalEnabled || cinemaEnabled
        self.liveMicFilterMode = liveMicFilter
        self.visualMode = visualMode
        os_unfair_lock_unlock(&stateLock)
    }

    func setSpectrumEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&stateLock)
        self.spectrumEnabled = enabled
        os_unfair_lock_unlock(&stateLock)
    }

    func updateTasteProfile(_ profile: VibeTasteProfile) {
        dspQueue.async { [weak self] in
            self?.intelligence.tasteProfile = profile
        }
    }

    /// #101 Track-Skip / Scrub / Automix Crossfade handshake.
    func notifyTrackTransition(isCrossfade: Bool) {
        let now = CACurrentMediaTime()
        dspQueue.async { [weak self] in
            guard let self else { return }
            self.fastAGCUntilTime = now + 0.080
            if isCrossfade {
                self.beatGrid.softenForTransition()
            } else {
                self.beatGrid.reset()
                self.dropDynamics.reset()
            }
        }
    }

    /// Queries the current BeatGridTracker's predicted next beat & subdivisions (for `Vibe Rhythm` & #75).
    func nextPredictedBeatTime(after time: Double) -> Double? {
        dspQueue.sync {
            beatGrid.nextPredictedBeatTime(after: time)
        }
    }

    static func probeSystemAudioPermission() -> (granted: Bool, message: String?) {
        guard #available(macOS 14.2, *) else {
            return (false, "macOS 14.2+ required for driverless audio capture.")
        }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.name = "VibePAD Permission Check"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var probeID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(desc, &probeID)
        if status == noErr, probeID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(probeID)
            return (true, nil)
        }
        return (
            false,
            "On first launch, allow System Audio Recording Only when prompted by macOS so VibePAD can analyze playing media locally. No audio is ever recorded or sent anywhere."
        )
    }

    func start(targetProcessIDs: [AudioObjectID]? = nil, tapLabel: String = "VibePAD System Audio Tap") {
        os_unfair_lock_lock(&stateLock)
        liveMicRequestGeneration &+= 1 // AA-3: invalidate any pending mic permission callback
        os_unfair_lock_unlock(&stateLock)

        let idsCopy = targetProcessIDs
        dspQueue.async { [weak self] in
            self?.startInternal(targetProcessIDs: idsCopy, tapLabel: tapLabel)
        }
    }

    func startLiveMic() {
        os_unfair_lock_lock(&stateLock)
        liveMicRequestGeneration &+= 1
        let gen = liveMicRequestGeneration
        os_unfair_lock_unlock(&stateLock)

        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        switch auth {
        case .authorized:
            dspQueue.async { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                let stillCurrent = (self.liveMicRequestGeneration == gen)
                os_unfair_lock_unlock(&self.stateLock)
                guard stillCurrent else { return }
                self.startLiveMicInternal()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                let stillCurrent = (self.liveMicRequestGeneration == gen)
                os_unfair_lock_unlock(&self.stateLock)
                guard stillCurrent else { return } // AA-3: user cancelled/stopped before granting!
                if granted {
                    self.dspQueue.async {
                        os_unfair_lock_lock(&self.stateLock)
                        let ok = (self.liveMicRequestGeneration == gen)
                        os_unfair_lock_unlock(&self.stateLock)
                        guard ok else { return }
                        self.startLiveMicInternal()
                    }
                } else {
                    self.emitState(.error("Microphone permission required for Live Mic. Enable VibePAD in System Settings → Privacy & Security → Microphone."))
                }
            }
        case .denied, .restricted:
            emitState(.error("Microphone permission required for Live Mic. Enable VibePAD in System Settings → Privacy & Security → Microphone."))
        @unknown default:
            emitState(.error("Microphone permission unavailable."))
        }
    }

    func stop() {
        os_unfair_lock_lock(&stateLock)
        liveMicRequestGeneration &+= 1 // AA-3: cancel any pending requestAccess callback
        os_unfair_lock_unlock(&stateLock)

        dspQueue.sync { [weak self] in
            self?.stopInternal(notifyStopped: true)
        }
    }

    private func updateEffectiveSampleRate(_ rawSR: Double) {
        let safeSR = (rawSR.isFinite && rawSR >= 8_000 && rawSR <= 384_000) ? rawSR : 48_000.0
        let decim = Self.decimationFactor(for: safeSR)
        rawSampleRate = safeSR
        decimationFactor = decim
        sampleRate = safeSR / Double(decim)
    }

    private func startInternal(targetProcessIDs: [AudioObjectID]?, tapLabel: String) {
        stopInternal(notifyStopped: false)
        liveMicMode = false
        inputPCMFormat = .float32
        currentTargetProcessIDs = targetProcessIDs
        currentTapLabel = tapLabel

        if #available(macOS 14.2, *) {
            do {
                try setupCoreAudioProcessTap(targetProcessIDs: targetProcessIDs, tapLabel: tapLabel)
                resetDSPState()

                os_unfair_lock_lock(&stateLock)
                isRunning = true
                isSleeping = false
                lastNonSilentTime = CACurrentMediaTime()
                latestInputRMS = 0
                outroBelowReleaseTime = 0
                os_unfair_lock_unlock(&stateLock)

                startTickTimer()
                emitState(.active)
            } catch {
                stopInternal(notifyStopped: false)
                emitState(.error(error.localizedDescription))
            }
        } else {
            emitState(.error("macOS 14.2+ required for driverless audio capture."))
        }
    }

    private func startLiveMicInternal() {
        stopInternal(notifyStopped: false)
        liveMicMode = true
        currentTargetProcessIDs = nil
        currentTapLabel = "VibePAD Live Mic"

        do {
            try setupCoreAudioLiveMic()
            resetDSPState()

            let now = CACurrentMediaTime()
            os_unfair_lock_lock(&stateLock)
            isRunning = true
            isSleeping = false
            lastNonSilentTime = now
            latestInputRMS = 0
            outroBelowReleaseTime = 0
            micCalibrationEndTime = now + 0.50
            micCalibrationSumRMS = 0
            micCalibrationCount = 0
            micNoiseFloorRMS = silenceThresholdRMS
            micMinFloorWindow = 0.08
            micMinFloorTimer = 0
            micSmoothRMS = silenceThresholdRMS * 1.5
            pendingMicClapStrength = 0
            os_unfair_lock_unlock(&stateLock)

            startTickTimer()
            emitState(.active)
        } catch {
            stopInternal(notifyStopped: false)
            emitState(.error(error.localizedDescription))
        }
    }

    private func stopInternal(notifyStopped: Bool) {
        os_unfair_lock_lock(&stateLock)
        isRunning = false
        isSleeping = false
        pendingMicClapStrength = 0
        os_unfair_lock_unlock(&stateLock)

        stopTickTimer()
        removeDefaultOutputListener()
        removeDefaultInputListener()
        teardownCoreAudioTap()
        teardownCoreAudioLiveMic()
        ringBuffer.clear()
        liveMicMode = false
        currentTargetProcessIDs = nil

        if notifyStopped {
            emitState(.stopped)
        }
    }

    // MARK: - Core Audio Live Mic Input Setup (#124 AirPods Stereo Protection + AA-2 Format Detection)

    private func setupCoreAudioLiveMic() throws {
        let devID = selectPreferredMicDeviceID()
        guard devID != kAudioObjectUnknown else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No microphone input device detected."]
            )
        }

        // AA-2: Detect Float32 / Int16 / Int32 PCM format & sample rate
        var inputASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var asbdAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(devID, &asbdAddr, 0, nil, &asbdSize, &inputASBD) == noErr {
            let isFloat = (inputASBD.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            let isSignedInt = (inputASBD.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
            if isFloat {
                inputPCMFormat = .float32
            } else if isSignedInt && inputASBD.mBitsPerChannel == 16 {
                inputPCMFormat = .int16
            } else if isSignedInt && inputASBD.mBitsPerChannel == 32 {
                inputPCMFormat = .int32
            } else {
                inputPCMFormat = .float32
            }
            if inputASBD.mSampleRate > 8000 {
                updateEffectiveSampleRate(inputASBD.mSampleRate)
            } else {
                updateEffectiveSampleRate(48_000.0)
            }
        } else {
            inputPCMFormat = .float32
            var nomSR: Float64 = 48_000.0
            var srSize = UInt32(MemoryLayout<Float64>.size)
            var srAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(devID, &srAddr, 0, nil, &srSize, &nomSR) == noErr, nomSR > 8000 {
                updateEffectiveSampleRate(nomSR)
            } else {
                updateEffectiveSampleRate(48_000.0)
            }
        }

        var createdIOProc: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProc, devID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.handleAudioIOBuffer(inInputData)
        }
        guard ioStatus == noErr, let createdIOProc else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(ioStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to open microphone input (OSStatus \(ioStatus))."]
            )
        }

        self.micDeviceID = devID
        self.micIOProcID = createdIOProc

        let startStatus = AudioDeviceStart(devID, createdIOProc)
        guard startStatus == noErr else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(startStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to start Live Mic capture (OSStatus \(startStatus))."]
            )
        }

        installDefaultInputListener()
    }

    /// #124 Live Mic AirPods Stereo Protection: if Bluetooth headphones are the active output AND
    /// the default input is Bluetooth, pick the MacBook's built-in microphone so macOS never drops
    /// AirPods playback into muffled 16 kHz Hands-Free Profile (HFP).
    private func selectPreferredMicDeviceID() -> AudioDeviceID {
        var defaultIn = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &inAddr, 0, nil, &size, &defaultIn)

        var defaultOut = AudioDeviceID(kAudioObjectUnknown)
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &outAddr, 0, nil, &size, &defaultOut)

        let outIsBT = Self.isBluetoothDevice(defaultOut)
        let inIsBT = Self.isBluetoothDevice(defaultIn)
        if outIsBT && inIsBT, let builtInMic = Self.findBuiltInMicrophoneDeviceID() {
            return builtInMic
        }
        return defaultIn
    }

    private static func isBluetoothDevice(_ devID: AudioDeviceID) -> Bool {
        guard devID != kAudioObjectUnknown else { return false }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func findBuiltInMicrophoneDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return nil }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &devices) == noErr else {
            return nil
        }

        for dev in devices where dev != kAudioObjectUnknown {
            var transport: UInt32 = 0
            var trSize = UInt32(MemoryLayout<UInt32>.size)
            var trAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(dev, &trAddr, 0, nil, &trSize, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBuiltIn else { continue }

            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfgSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, nil, &cfgSize) == noErr,
                  cfgSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { continue }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(cfgSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { raw.deallocate() }
            let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
            if AudioObjectGetPropertyData(dev, &streamAddr, 0, nil, &cfgSize, abl) == noErr {
                let list = UnsafeMutableAudioBufferListPointer(abl)
                let inCh = list.reduce(0) { $0 + Int($1.mNumberChannels) }
                if inCh > 0 { return dev }
            }
        }
        return nil
    }

    private func teardownCoreAudioLiveMic() {
        if micDeviceID != kAudioObjectUnknown, let proc = micIOProcID {
            _ = AudioDeviceStop(micDeviceID, proc)
            _ = AudioDeviceDestroyIOProcID(micDeviceID, proc)
        }
        micIOProcID = nil
        micDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    private func installDefaultInputListener() {
        removeDefaultInputListener()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.dspQueue.async {
                os_unfair_lock_lock(&self.stateLock)
                let running = self.isRunning
                os_unfair_lock_unlock(&self.stateLock)
                if running && self.liveMicMode {
                    self.startLiveMicInternal()
                }
            }
        }
        defaultInputListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, dspQueue, block)
    }

    private func removeDefaultInputListener() {
        guard let block = defaultInputListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, dspQueue, block)
        defaultInputListenerBlock = nil
    }

    // MARK: - Core Audio Process Tap Setup

    @available(macOS 14.2, *)
    private func setupCoreAudioProcessTap(targetProcessIDs: [AudioObjectID]?, tapLabel: String) throws {
        let tapDesc: CATapDescription
        if let targets = targetProcessIDs, !targets.isEmpty {
            tapDesc = CATapDescription(stereoMixdownOfProcesses: targets)
            tapDesc.name = tapLabel
        } else {
            tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            tapDesc.name = tapLabel
        }
        tapDesc.uuid = UUID()
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(tapStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: "On first launch, allow System Audio Recording Only when prompted by macOS so VibePAD can analyze playing media locally. No audio is ever recorded or sent anywhere."
                ]
            )
        }
        self.tapID = createdTapID

        var tapFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(createdTapID, &formatAddr, 0, nil, &formatSize, &tapFormat) == noErr,
           tapFormat.mSampleRate > 8000 {
            updateEffectiveSampleRate(tapFormat.mSampleRate)
        } else {
            updateEffectiveSampleRate(48_000.0)
        }

        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
            kAudioSubTapDriftCompensationKey: true
        ]

        var aggID = AudioObjectID(kAudioObjectUnknown)
        var aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VibePAD Tap Device",
            kAudioAggregateDeviceUIDKey: "com.vibepad.agg.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [tapEntry]
        ]

        var aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
        usesFallbackOutputSubdevice = false

        if aggStatus != noErr || aggID == kAudioObjectUnknown {
            if let outputUID = defaultOutputDeviceUID() {
                aggDict[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
                aggDict[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
                aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
                usesFallbackOutputSubdevice = (aggStatus == noErr)
            }
        }

        guard aggStatus == noErr, aggID != kAudioObjectUnknown else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(aggStatus),
                userInfo: [NSLocalizedDescriptionKey: "Could not create audio capture device (OSStatus \(aggStatus))."]
            )
        }
        self.aggregateDeviceID = aggID

        var inputASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var asbdAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(aggID, &asbdAddr, 0, nil, &asbdSize, &inputASBD) == noErr,
           inputASBD.mSampleRate > 8000 {
            updateEffectiveSampleRate(inputASBD.mSampleRate)
        }

        var createdIOProc: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProc, aggID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.handleAudioIOBuffer(inInputData)
        }
        guard ioStatus == noErr, let createdIOProc else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(ioStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to attach audio callback (OSStatus \(ioStatus))."]
            )
        }
        self.ioProcID = createdIOProc

        let startStatus = AudioDeviceStart(aggID, createdIOProc)
        guard startStatus == noErr else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(startStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to start audio capture (OSStatus \(startStatus))."]
            )
        }

        if usesFallbackOutputSubdevice {
            installDefaultOutputListener()
        }
    }

    private func teardownCoreAudioTap() {
        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                _ = AudioDeviceStop(aggregateDeviceID, ioProcID)
                _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        ioProcID = nil
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)

        if #available(macOS 14.2, *), tapID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func defaultOutputDeviceUID() -> String? {
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown else { return nil }

        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, &uid) == noErr,
              let cfStr = uid?.takeRetainedValue() else { return nil }
        return cfStr as String
    }

    private func installDefaultOutputListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.dspQueue.async {
                os_unfair_lock_lock(&self.stateLock)
                let running = self.isRunning
                os_unfair_lock_unlock(&self.stateLock)
                if running {
                    self.startInternal(
                        targetProcessIDs: self.currentTargetProcessIDs,
                        tapLabel: self.currentTapLabel
                    )
                }
            }
        }
        defaultDeviceListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, dspQueue, block)
    }

    private func removeDefaultOutputListener() {
        guard let block = defaultDeviceListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, dspQueue, block)
        defaultDeviceListenerBlock = nil
    }

    // MARK: - Real-Time Audio Callback (Zero Allocations, AA-1 Decimation + AA-2 PCM Decode)

    private func handleAudioIOBuffer(_ inputData: UnsafePointer<AudioBufferList>?) {
        guard let inputData else { return }
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !bufferList.isEmpty else { return }

        let decim = decimationFactor
        let pcmFmt = inputPCMFormat
        var blockRMS: Float = 0

        if bufferList.count == 1 {
            let buf = bufferList[0]
            guard let rawData = buf.mData, buf.mDataByteSize >= 2 else { return }
            let channels = max(1, Int(buf.mNumberChannels))
            if pcmFmt == .float32 {
                let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                let frames = totalFloats / channels
                let ptr = rawData.assumingMemoryBound(to: Float.self)
                blockRMS = channels == 1
                    ? ringBuffer.pushMono(samples: ptr, count: frames, decim: decim)
                    : ringBuffer.pushInterleaved(samples: ptr, frames: frames, channels: channels, decim: decim)
            } else {
                let decoded = Self.decodePCMToFloat(rawData: rawData, byteSize: Int(buf.mDataByteSize), format: pcmFmt, dest: &pcmDecodeScratch)
                let frames = decoded / channels
                pcmDecodeScratch.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress, frames > 0 {
                        blockRMS = channels == 1
                            ? ringBuffer.pushMono(samples: base, count: frames, decim: decim)
                            : ringBuffer.pushInterleaved(samples: base, frames: frames, channels: channels, decim: decim)
                    }
                }
            }
        } else if bufferList.count >= 2 {
            let buf0 = bufferList[0]
            let buf1 = bufferList[1]
            if let raw0 = buf0.mData, let raw1 = buf1.mData, buf0.mDataByteSize >= 2, buf1.mDataByteSize >= 2 {
                if pcmFmt == .float32 {
                    let frames = min(Int(buf0.mDataByteSize), Int(buf1.mDataByteSize)) / MemoryLayout<Float>.size
                    blockRMS = ringBuffer.pushNonInterleavedStereo(
                        left: raw0.assumingMemoryBound(to: Float.self),
                        right: raw1.assumingMemoryBound(to: Float.self),
                        frames: frames,
                        decim: decim
                    )
                } else {
                    let nL = Self.decodePCMToFloat(rawData: raw0, byteSize: Int(buf0.mDataByteSize), format: pcmFmt, dest: &pcmDecodeScratch)
                    let nR = Self.decodePCMToFloat(rawData: raw1, byteSize: Int(buf1.mDataByteSize), format: pcmFmt, dest: &pcmDecodeScratchR)
                    let frames = min(nL, nR)
                    pcmDecodeScratch.withUnsafeBufferPointer { ptrL in
                        pcmDecodeScratchR.withUnsafeBufferPointer { ptrR in
                            if let bL = ptrL.baseAddress, let bR = ptrR.baseAddress, frames > 0 {
                                blockRMS = ringBuffer.pushNonInterleavedStereo(left: bL, right: bR, frames: frames, decim: decim)
                            }
                        }
                    }
                }
            } else if let raw0 = buf0.mData, buf0.mDataByteSize >= 2 {
                let n = Self.decodePCMToFloat(rawData: raw0, byteSize: Int(buf0.mDataByteSize), format: pcmFmt, dest: &pcmDecodeScratch)
                pcmDecodeScratch.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress, n > 0 {
                        blockRMS = ringBuffer.pushMono(samples: base, count: n, decim: decim)
                    }
                }
            }
        }

        let now = CACurrentMediaTime()
        let selfEchoActive = vibeLink?.isTapticSelfEchoWindow(at: now) ?? false // #107
        var shouldWake = false

        os_unfair_lock_lock(&stateLock)
        latestInputRMS = blockRMS
        let isMic = liveMicMode

        if isMic {
            if now < micCalibrationEndTime {
                micCalibrationSumRMS += blockRMS
                micCalibrationCount += 1
                let avgFloor = micCalibrationSumRMS / Float(max(1, micCalibrationCount))
                micNoiseFloorRMS = max(silenceThresholdRMS, min(0.08, avgFloor))
                micSmoothRMS = micNoiseFloorRMS
                lastNonSilentTime = now
            } else {
                // #106 Continuous adaptive minimum-statistics room noise-floor tracker
                if !selfEchoActive && blockRMS > 0 {
                    micMinFloorWindow = min(micMinFloorWindow, blockRMS)
                }
                micMinFloorTimer += 0.010
                if micMinFloorTimer >= 1.5 {
                    let targetFloor = max(silenceThresholdRMS, min(0.08, micMinFloorWindow))
                    micNoiseFloorRMS += (targetFloor - micNoiseFloorRMS) * (targetFloor < micNoiseFloorRMS ? 0.35 : 0.14)
                    micMinFloorWindow = max(blockRMS, silenceThresholdRMS)
                    micMinFloorTimer = 0
                }

                let effectiveSilence = max(silenceThresholdRMS, micNoiseFloorRMS * 1.45)
                let effectiveWake = max(wakeThresholdRMS, micNoiseFloorRMS * 1.70)

                // Fast RMS transient detector for Claps / Snaps / Desk Taps (#107 self-echo blanked)
                let clapBaseline = max(micNoiseFloorRMS * 3.8, micSmoothRMS * 2.45)
                if !selfEchoActive && blockRMS > max(0.022, clapBaseline) && (now - lastClapOnsetTime) > 0.14 {
                    let ratio = blockRMS / max(0.008, clapBaseline)
                    let strength = min(1.0, max(0.35, (ratio - 0.85) * 0.65))
                    pendingMicClapStrength = max(pendingMicClapStrength, strength)
                }

                let smoothAlpha: Float = blockRMS > micSmoothRMS ? 0.12 : 0.04
                micSmoothRMS += (blockRMS - micSmoothRMS) * smoothAlpha

                if isSleeping {
                    if !selfEchoActive && blockRMS >= effectiveWake {
                        lastNonSilentTime = now
                        isSleeping = false
                        shouldWake = true
                    }
                } else if blockRMS >= effectiveSilence {
                    lastNonSilentTime = now
                }
            }
        } else {
            // #2 Fade-Out Outro Hysteresis: separate wake vs lower release threshold
            if isSleeping {
                if blockRMS >= wakeThresholdRMS {
                    lastNonSilentTime = now
                    isSleeping = false
                    outroBelowReleaseTime = 0
                    shouldWake = true
                }
            } else if blockRMS >= releaseThresholdRMS {
                lastNonSilentTime = now
                outroBelowReleaseTime = 0
            }
        }
        os_unfair_lock_unlock(&stateLock)

        if shouldWake {
            dspQueue.async { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                let running = self.isRunning
                os_unfair_lock_unlock(&self.stateLock)
                guard running else { return }
                self.startTickTimer()
                self.emitState(.active)
            }
        }
    }

    // MARK: - DSP Analysis Loop (100 Hz When Active, 0 Hz When Auto-Sleeping)

    private func startTickTimer() {
        stopTickTimer()
        lastTickTimestamp = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: dspQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.analyzeTick()
        }
        tickTimer = timer
        timer.resume()
    }

    private func stopTickTimer() {
        tickTimer?.cancel()
        tickTimer = nil
    }

    func resetDSPState() {
        lastTickTimestamp = -1
        fastAGCUntilTime = -1
        agcPeak = 0.04
        quietPostDropElapsed = 0.0
        vocalAgcPeak = 0.018
        cinemaAgcPeak = 0.055
        ringtoneAgcPeak = 0.025
        subAvg = 0.001
        kickAvg = 0.001
        rhythmAvg = 0.001
        vocalAvg = 0.001
        cinemaImpactAvg = 0.002
        cinemaBroadbandPrev = 0
        ringtoneAvg = 0.001
        prevKickVal = 0
        prevFastKickVal = 0
        prevRhythmVal = 0
        prevVocalVal = 0
        prevConsonantVal = 0
        prevCinemaImpact = 0
        prevRingtoneVal = 0
        lastKickOnsetTime = 0
        lastRhythmOnsetTime = 0
        lastSyllableOnsetTime = 0
        lastVoicedVocalTime = 0
        lastCinemaImpactTime = 0
        lastRingtoneOnsetTime = 0
        smoothDialogGate = 0.0
        plosiveHoldTime = 0.0
        smoothCentroidHz = 78.0
        smooth808Hz = 78.0
        prev808RawHz = 78.0
        logDrumGlideHzOut = 0
        prevBrickwallCentroid = 900.0
        ambientLFOPhase = 0
        hasPrevLowPhase = false
        prevPeak808Bin = -1
        trackedF0 = 165.0
        trackedF1 = 500.0
        trackedF2 = 1550.0
        trackedF3 = 2650.0
        medF0.reset(165.0)
        medF1.reset(500.0)
        medF2.reset(1550.0)
        medF3.reset(2650.0)
        wasVoicedPrev = false
        smoothRingtoneCentroid = 0.5
        midAgcPeak = 0.025
        shortDropEnergy = 0.0
        longDropBaseline = 0.12 // AA-4 faster initial Drop-Bloom warmup
        dropBloomValue = 0.0
        dropWarmupFrames = 0
        lastDropBloomTime = 0
        prevMicBroadband = 0
        lastClapOnsetTime = 0
        beatGrid.reset()
        dropDynamics.reset()
        studioDSP.reset()
        vibratoTracker.reset()
        avgDSPComputeMs = 0
        os_unfair_lock_lock(&stateLock)
        latestAudioTelemetry = AudioAnalyzerTelemetry(sampleRateHz: rawSampleRate, isSilent: true)
        os_unfair_lock_unlock(&stateLock)
        intelligence.reset()
        for i in 0..<visualBars.count { visualBars[i] = 0 }
    }

    // MARK: - Zero-Allocation vDSP FFT & Power-Spectrum Helpers (Section 3.0.B #2)

    private func computeSpectrum2048(source: [Float], powerDest: inout [Float], magDest: inout [Float], needMag: Bool) {
        guard let fftSetup2048 else { return }
        let halfN = fftSize / 2
        vDSP_vmul(source, 1, hann2048, 1, &windowed2048, 1, vDSP_Length(fftSize))

        real2048.withUnsafeMutableBufferPointer { rb in
            imag2048.withUnsafeMutableBufferPointer { ib in
                var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                windowed2048.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup2048, &split, 1, log2N, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &powerDest, 1, vDSP_Length(halfN))
            }
        }
        var invScale = Float(1.0 / Double(fftSize * fftSize))
        vDSP_vsmul(powerDest, 1, &invScale, &powerDest, 1, vDSP_Length(halfN))
        if needMag {
            var count32 = Int32(halfN)
            vvsqrtf(&magDest, powerDest, &count32)
        }
    }

    /// #100 Ultra-fast 512-sample (10.7 ms at 48 kHz) latest-tail FFT for crisp kick/snare/clap transients.
    private func computeFastPower512(source2048: [Float], powerDest: inout [Float]) {
        guard let fftSetup512 else { return }
        let halfN = fastFFTSize / 2
        let offset = fftSize - fastFFTSize
        source2048.withUnsafeBufferPointer { srcBuf in
            vDSP_vmul(srcBuf.baseAddress!.advanced(by: offset), 1, hann512, 1, &windowed512, 1, vDSP_Length(fastFFTSize))
        }
        fastReal512.withUnsafeMutableBufferPointer { rb in
            fastImag512.withUnsafeMutableBufferPointer { ib in
                var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                windowed512.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup512, &split, 1, log2FastN, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &powerDest, 1, vDSP_Length(halfN))
            }
        }
        var invScale = Float(1.0 / Double(fastFFTSize * fastFFTSize))
        vDSP_vsmul(powerDest, 1, &invScale, &powerDest, 1, vDSP_Length(halfN))
    }

    private func computeLatestMagnitudes1024(source2048: [Float], into dest: inout [Float]) {
        guard let fftSetup1024 else { return }
        let halfN = vocalFFTSize / 2
        let offset = fftSize - vocalFFTSize

        source2048.withUnsafeBufferPointer { srcBuf in
            vDSP_vmul(srcBuf.baseAddress!.advanced(by: offset), 1, hann1024, 1, &windowed1024, 1, vDSP_Length(vocalFFTSize))
        }

        real1024.withUnsafeMutableBufferPointer { rb in
            imag1024.withUnsafeMutableBufferPointer { ib in
                var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                windowed1024.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup1024, &split, 1, log2VocalN, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &dest, 1, vDSP_Length(halfN))
            }
        }
        var invScale = Float(1.0 / Double(vocalFFTSize * vocalFFTSize))
        vDSP_vsmul(dest, 1, &invScale, &dest, 1, vDSP_Length(halfN))
        var count32 = Int32(halfN)
        vvsqrtf(&dest, dest, &count32)
    }

    /// SIMD single-call vDSP_sve band RMS directly over power array `|X[k]|^2` (Section 3.0.B #2).
    @inline(__always)
    private func powerBandRMS(_ power: [Float], _ range: Range<Int>) -> Float {
        let count = range.count
        guard count > 0, range.lowerBound >= 0, range.upperBound <= power.count else { return 0 }
        var sum: Float = 0
        power.withUnsafeBufferPointer { ptr in
            vDSP_sve(ptr.baseAddress!.advanced(by: range.lowerBound), 1, &sum, vDSP_Length(count))
        }
        let v = sqrtf(max(0, sum) / Float(count))
        return v.isFinite ? v : 0
    }

    @inline(__always)
    private func powerBandTotal(_ power: [Float], _ range: Range<Int>) -> Float {
        let count = range.count
        guard count > 0, range.lowerBound >= 0, range.upperBound <= power.count else { return 0 }
        var sum: Float = 0
        power.withUnsafeBufferPointer { ptr in
            vDSP_sve(ptr.baseAddress!.advanced(by: range.lowerBound), 1, &sum, vDSP_Length(count))
        }
        let v = sqrtf(max(0, sum))
        return v.isFinite ? v : 0
    }

    private func inversePower512ToACF(into dest: inout [Float]) {
        guard let fftSetup512 else { return }
        let half = evalFFTSize / 2
        for i in 0..<half { acfImag512[i] = 0 }

        acfReal512.withUnsafeMutableBufferPointer { rb in
            acfImag512.withUnsafeMutableBufferPointer { ib in
                var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                vDSP_fft_zrip(fftSetup512, &split, 1, log2EvalN, FFTDirection(FFT_INVERSE))
                dest.withUnsafeMutableBytes { raw in
                    vDSP_ztoc(&split, 1, raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
                }
            }
        }
    }

    private func inversePower256ToACF(into dest: inout [Float]) {
        guard let fftSetup256 else { return }
        let half = acfFFTSize / 2
        for i in 0..<half { acfImag256[i] = 0 }

        acfReal256.withUnsafeMutableBufferPointer { rb in
            acfImag256.withUnsafeMutableBufferPointer { ib in
                var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                vDSP_fft_zrip(fftSetup256, &split, 1, log2AcfN, FFTDirection(FFT_INVERSE))
                dest.withUnsafeMutableBytes { raw in
                    vDSP_ztoc(&split, 1, raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
                }
            }
        }
    }

    private static func hannWindowACF(_ u: Double) -> Double {
        let clamped = max(0.0, min(0.99, u))
        let oneMinus = 1.0 - clamped
        let twoPiU = 2.0 * .pi * clamped
        return oneMinus * (2.0 / 3.0 + (1.0 / 3.0) * cos(twoPiU)) + sin(twoPiU) / (2.0 * .pi)
    }

    private func pickFormantPeak(
        in range: Range<Int>,
        binHz: Double,
        previousHz: Double
    ) -> (hz: Double, amp: Float, sharpness: Float) {
        let lo = max(2, range.lowerBound)
        let hi = min(fusedFormantEnvelope.count - 3, range.upperBound)
        guard lo < hi else { return (previousHz, 0.1, 0) }

        var bestBin = lo
        var bestScore: Float = -1
        var bestAmp: Float = 0.1
        var bestSharpness: Float = 0

        for b in lo..<hi {
            let v = fusedFormantEnvelope[b]
            guard v > 0 else { continue }
            let isPeak = v >= fusedFormantEnvelope[b - 1] && v >= fusedFormantEnvelope[b + 1]
            let shoulder = (fusedFormantEnvelope[b - 2] + fusedFormantEnvelope[b + 2]) * 0.5
            let sharpness = v / max(shoulder, 1e-5)

            let freq = Double(b) * binHz
            let octDist = abs(log2(max(1.0, freq) / max(1.0, previousHz)))
            let continuity = Float(1.0 / (1.0 + octDist * 0.28))
            let score = v * continuity * (isPeak ? 1.35 : 0.78) * min(1.8, max(0.75, sharpness * 0.7))

            if score > bestScore {
                bestScore = score
                bestBin = b
                bestAmp = v
                bestSharpness = sharpness
            }
        }

        let left = fusedFormantEnvelope[bestBin - 1]
        let center = fusedFormantEnvelope[bestBin]
        let right = fusedFormantEnvelope[bestBin + 1]
        let denom = left - 2.0 * center + right
        var offset = 0.0
        if abs(denom) > 1e-8 {
            offset = max(-0.5, min(0.5, Double(0.5 * (left - right) / denom)))
        }
        return ((Double(bestBin) + offset) * binHz, bestAmp, bestSharpness)
    }

    private func extractOrderedFormants(
        binHz: Double,
        pitchHz: Double
    ) -> (f1Hz: Double, f1Amp: Float, f2Hz: Double, f2Amp: Float, f3Hz: Double, f3Amp: Float, f3Sharp: Bool) {
        let f1Floor = min(330.0, max(235.0, pitchHz * 1.12))
        let minBin = max(2, Int(floor(f1Floor / binHz)))
        let maxBin = min(fusedFormantEnvelope.count - 3, Int(ceil(3950.0 / binHz)))

        var maxEnv: Float = 1e-6
        for b in minBin..<maxBin {
            if fusedFormantEnvelope[b] > maxEnv { maxEnv = fusedFormantEnvelope[b] }
        }

        var peakCount = 0
        for b in minBin..<maxBin {
            let v = fusedFormantEnvelope[b]
            guard v > maxEnv * 0.070, v >= fusedFormantEnvelope[b - 1], v > fusedFormantEnvelope[b + 1] else {
                continue
            }
            let shoulder = (fusedFormantEnvelope[b - 2] + fusedFormantEnvelope[b + 2]) * 0.5
            let sharpness = v / max(shoulder, 1e-5)
            guard sharpness >= 1.03 else { continue }

            let left = fusedFormantEnvelope[b - 1]
            let right = fusedFormantEnvelope[b + 1]
            let denom = left - 2.0 * v + right
            var offset = 0.0
            if abs(denom) > 1e-8 {
                offset = max(-0.5, min(0.5, Double(0.5 * (left - right) / denom)))
            }
            let freq = (Double(b) + offset) * binHz

            if peakCount < peakFreqs.count {
                peakFreqs[peakCount] = freq
                peakAmps[peakCount] = v
                peakSharps[peakCount] = sharpness
                peakCount += 1
            }
        }

        var f1Idx = -1
        var f1BestScore: Float = -1
        for i in 0..<peakCount {
            let f = peakFreqs[i]
            guard f >= f1Floor && f <= 950.0 else { continue }
            let octDist = abs(log2(f / max(f1Floor, trackedF1)))
            let continuity = Float(1.0 / (1.0 + octDist * 0.22))
            let lowBias: Float = f < 620.0 ? 1.15 : 0.94
            let score = peakAmps[i] * continuity * lowBias * min(1.6, peakSharps[i] * 0.75)
            if score > f1BestScore {
                f1BestScore = score
                f1Idx = i
            }
        }
        if f1Idx > 0 && peakFreqs[f1Idx] > 580.0 {
            for i in 0..<f1Idx {
                if peakFreqs[i] >= max(265.0, f1Floor) && (peakFreqs[f1Idx] - peakFreqs[i]) >= 220.0 &&
                   peakAmps[i] >= peakAmps[f1Idx] * 0.40 && peakSharps[i] >= 1.08 {
                    f1Idx = i
                    break
                }
            }
        }

        let f1Hz: Double
        let f1Amp: Float
        if f1Idx >= 0 {
            f1Hz = peakFreqs[f1Idx]
            f1Amp = peakAmps[f1Idx]
        } else {
            let fb = pickFormantPeak(in: Int(floor(f1Floor / binHz))..<Int(ceil(950.0 / binHz)), binHz: binHz, previousHz: trackedF1)
            f1Hz = fb.hz; f1Amp = fb.amp
        }

        let f2Lo = max(f1Hz + 210.0, 620.0)
        var f2Idx = -1
        var f2BestScore: Float = -1
        for i in 0..<peakCount {
            let f = peakFreqs[i]
            guard f >= f2Lo && f <= 2750.0 else { continue }
            let octDist = abs(log2(f / max(620.0, trackedF2)))
            let continuity = Float(1.0 / (1.0 + octDist * 0.24))
            let f2ZoneBias: Float = f <= 2350.0 ? 1.12 : 0.88
            let score = peakAmps[i] * continuity * f2ZoneBias * min(1.75, peakSharps[i] * 0.80)
            if score > f2BestScore {
                f2BestScore = score
                f2Idx = i
            }
        }
        if f2Idx > 0 && peakFreqs[f2Idx] > 2350.0 {
            var altIdx = -1
            var altAmp: Float = 0
            for i in 0..<f2Idx {
                let f = peakFreqs[i]
                if f >= f2Lo && f <= 2150.0 && (peakFreqs[f2Idx] - f) >= 350.0 &&
                   peakAmps[i] >= peakAmps[f2Idx] * 0.42 && peakSharps[i] >= 1.07 {
                    if peakAmps[i] > altAmp {
                        altAmp = peakAmps[i]
                        altIdx = i
                    }
                }
            }
            if altIdx >= 0 { f2Idx = altIdx }
        }

        let f2Hz: Double
        let f2Amp: Float
        if f2Idx >= 0 {
            f2Hz = peakFreqs[f2Idx]
            f2Amp = peakAmps[f2Idx]
        } else {
            let fb = pickFormantPeak(in: Int(floor(f2Lo / binHz))..<Int(ceil(2750.0 / binHz)), binHz: binHz, previousHz: trackedF2)
            f2Hz = fb.hz; f2Amp = fb.amp
        }

        let f3Lo = max(f2Hz + 320.0, 1750.0)
        var f3Idx = -1
        var f3BestScore: Float = -1
        for i in 0..<peakCount {
            let f = peakFreqs[i]
            guard f >= f3Lo && f <= 3950.0 else { continue }
            let octDist = abs(log2(f / max(1750.0, trackedF3)))
            let continuity = Float(1.0 / (1.0 + octDist * 0.20))
            let score = peakAmps[i] * continuity * min(1.85, peakSharps[i] * 0.85)
            if score > f3BestScore {
                f3BestScore = score
                f3Idx = i
            }
        }

        let f3Hz: Double
        let f3Amp: Float
        let f3Sharp: Bool
        if f3Idx >= 0 {
            f3Hz = peakFreqs[f3Idx]; f3Amp = peakAmps[f3Idx]; f3Sharp = peakSharps[f3Idx] > 1.18
        } else {
            let fb = pickFormantPeak(in: Int(floor(f3Lo / binHz))..<Int(ceil(3950.0 / binHz)), binHz: binHz, previousHz: trackedF3)
            f3Hz = fb.hz; f3Amp = fb.amp; f3Sharp = fb.sharpness > 1.24
        }

        return (f1Hz, f1Amp, f2Hz, f2Amp, f3Hz, f3Amp, f3Sharp)
    }

    // MARK: - Deterministic Offline / Verification Entry Point (AA-1 Multi-SR Parity)

    func analyzeOfflineFrame(
        mid2048: [Float],
        side2048: [Float],
        sampleRate sr: Double,
        now: CFTimeInterval,
        vocalMode: Bool,
        cinemaMode: Bool = false,
        liveMic: Bool = false,
        pendingClap: Float = 0,
        sideFFT: Bool? = nil,
        liveMicFilter: LiveMicFilterMode = .musicAndClaps
    ) -> TactileFrame {
        let safeSR = (sr.isFinite && sr >= 8_000 && sr <= 384_000) ? sr : 48_000.0
        let decim = Self.decimationFactor(for: safeSR)
        guard mid2048.count >= fftSize, side2048.count >= fftSize else {
            return TactileFrame(isLiveMic: liveMic, sampleRateHz: safeSR, isSilent: true)
        }

        let effectiveSR: Double
        if decim > 1 && mid2048.count >= fftSize * decim && side2048.count >= fftSize * decim {
            // AA-1: Zero-alloc box decimation 2:1 (96 kHz -> 48 kHz) or 4:1 (192 kHz -> 48 kHz)
            let invD = 1.0 / Float(decim)
            let startIdx = mid2048.count - fftSize * decim
            for i in 0..<fftSize {
                var mAcc: Float = 0
                var sAcc: Float = 0
                let base = startIdx + i * decim
                for k in 0..<decim {
                    let rm = mid2048[base + k]
                    let rs = side2048[base + k]
                    mAcc += rm.isFinite ? max(-4.0, min(4.0, rm)) : 0
                    sAcc += rs.isFinite ? max(-4.0, min(4.0, rs)) : 0
                }
                timeBuffer[i] = mAcc * invD
                sideTimeBuffer[i] = sAcc * invD
            }
            effectiveSR = safeSR / Double(decim)
        } else {
            let startIdx = mid2048.count - fftSize
            for i in 0..<fftSize {
                let rm = mid2048[startIdx + i]
                let rs = side2048[startIdx + i]
                timeBuffer[i] = rm.isFinite ? max(-4.0, min(4.0, rm)) : 0
                sideTimeBuffer[i] = rs.isFinite ? max(-4.0, min(4.0, rs)) : 0
            }
            effectiveSR = safeSR
        }
        self.rawSampleRate = safeSR
        self.sampleRate = effectiveSR

        var rmsSq: Float = 0
        let latestStart = fftSize - 512
        for i in latestStart..<fftSize {
            let m = timeBuffer[i]
            rmsSq += m * m
        }
        let rms = sqrtf(rmsSq / 512.0)
        let dt: Float = lastTickTimestamp >= 0 ? vibeSafeDt(now - lastTickTimestamp) : 0.010
        lastTickTimestamp = now

        if !rms.isFinite || rms < silenceThresholdRMS * 0.65 {
            wasVoicedPrev = false
            var silent = TactileFrame(isLiveMic: liveMic, measuredDt: dt, sampleRateHz: safeSR, isSilent: true)
            silent.scene = intelligence.update(VibeIntelligenceInput(dt: dt, isSilent: true))
            publishTelemetrySnapshot(frame: silent, dspComputeMs: 0, captureIntervalMs: Double(dt) * 1000.0)
            return silent
        }
        let visMode: DSPVisualMode = cinemaMode ? .cinema : (vocalMode ? .lyrics : .bass)
        let runSide = sideFFT ?? (vocalMode || cinemaMode || true)
        let t0 = CACurrentMediaTime()
        let frame = computeTactileFrame(
            now: now,
            dt: dt,
            runVocalDSP: vocalMode,
            runCinemaDSP: cinemaMode,
            runSideFFT: runSide,
            runRingtoneDSP: false,
            isLiveMic: liveMic,
            liveMicFilter: liveMicFilter,
            pendingClap: pendingClap,
            currentVisual: visMode,
            computeSpectrum: false
        )
        let dspMs = max(0, (CACurrentMediaTime() - t0) * 1000.0)
        publishTelemetrySnapshot(frame: frame, dspComputeMs: dspMs, captureIntervalMs: Double(dt) * 1000.0)
        return frame
    }

    func telemetryDiagnostics() -> AudioAnalyzerTelemetry {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        return latestAudioTelemetry
    }

    private func publishTelemetrySnapshot(frame: TactileFrame, dspComputeMs: Double, captureIntervalMs: Double) {
        let safeDspMs = max(0, dspComputeMs.isFinite ? dspComputeMs : 0)
        if frame.isSilent {
            avgDSPComputeMs *= 0.7
            if avgDSPComputeMs < 0.001 { avgDSPComputeMs = 0 }
        } else {
            avgDSPComputeMs = avgDSPComputeMs <= 0 ? safeDspMs : (avgDSPComputeMs * 0.84 + safeDspMs * 0.16)
        }
        let snap = AudioAnalyzerTelemetry(
            avgDSPComputeMs: avgDSPComputeMs,
            lastDSPComputeMs: safeDspMs,
            captureIntervalMs: max(0, captureIntervalMs.isFinite ? captureIntervalMs : 0),
            sampleRateHz: frame.sampleRateHz,
            tinyMLClass: intelligence.dominantClass,
            tinyMLConfidence: intelligence.lastConfidence,
            tinyMLComputeUs: intelligence.lastInferenceUs,
            tinyMLInferenceCount: intelligence.inferenceCount,
            subBass: frame.subBass,
            kickEnergy: frame.kickEnergy,
            rhythmEnergy: frame.rhythmEnergy,
            vocalEnergy: frame.vocalEnergy,
            vocalTonality: frame.vocalTonality,
            cinemaLFE: frame.cinemaLFE,
            bassCentroidHz: frame.bassCentroidHz,
            melodic808Hz: frame.melodic808Hz,
            beatBPM: frame.beatBPM,
            beatConfidence: frame.beatConfidence,
            scene: frame.scene,
            isSilent: frame.isSilent
        )
        os_unfair_lock_lock(&stateLock)
        latestAudioTelemetry = snap
        os_unfair_lock_unlock(&stateLock)
    }

    private func analyzeTick() {
        let now = CACurrentMediaTime()
        let dt: Float = lastTickTimestamp >= 0 ? vibeSafeDt(now - lastTickTimestamp) : 0.010
        lastTickTimestamp = now

        os_unfair_lock_lock(&stateLock)
        let running = isRunning
        let isMic = liveMicMode
        let calibrating = isMic && (now < micCalibrationEndTime)
        let floorRMS = isMic ? max(silenceThresholdRMS, micNoiseFloorRMS * 1.45) : releaseThresholdRMS
        let silentDuration = now - lastNonSilentTime
        let currentRMS = latestInputRMS
        let runVocalDSP = vocalModeEnabled
        let runCinemaDSP = cinemaModeEnabled
        let runSideFFT = sideFFTEnabled || runVocalDSP || runCinemaDSP
        let runRingtoneDSP = ringtoneModeEnabled
        let micFilter = liveMicFilterMode
        let currentVisual = visualMode
        let wantSpectrum = spectrumEnabled
        let latchedClap = pendingMicClapStrength
        pendingMicClapStrength = 0

        if running && !calibrating && !isSleeping && silentDuration >= silenceSleepDelay {
            isSleeping = true
            os_unfair_lock_unlock(&stateLock)

            stopTickTimer()
            for i in 0..<visualBars.count { visualBars[i] = 0 }
            wasVoicedPrev = false
            beatGrid.reset()
            dropDynamics.reset()
            let sleepingFrame = TactileFrame(isLiveMic: isMic, measuredDt: dt, sampleRateHz: rawSampleRate, spectrum: TactileFrame.emptySpectrum, isSilent: true)
            publishTelemetrySnapshot(frame: sleepingFrame, dspComputeMs: 0, captureIntervalMs: 0)
            onTactileFrame?(sleepingFrame)
            emitState(.sleeping)
            return
        }

        // #2 Fade-Out Outro Hysteresis (~180 ms release hold prevents -55 dBFS outro flutter)
        if !isMic && currentRMS < floorRMS {
            outroBelowReleaseTime += dt
        } else {
            outroBelowReleaseTime = 0
        }
        let outroQuiet = !isMic ? (outroBelowReleaseTime >= 0.180 && silentDuration > 0.25) : (currentRMS < floorRMS * 0.65 && silentDuration > 0.35)
        os_unfair_lock_unlock(&stateLock)
        guard running else { return }

        if calibrating {
            onTactileFrame?(TactileFrame(isLiveMic: true, isCalibratingMic: true, measuredDt: dt, sampleRateHz: rawSampleRate, spectrum: TactileFrame.emptySpectrum, isSilent: true))
            return
        }

        if outroQuiet && latchedClap <= 0.05 {
            wasVoicedPrev = false
            var quiet = TactileFrame(isLiveMic: isMic, measuredDt: dt, sampleRateHz: rawSampleRate, spectrum: TactileFrame.emptySpectrum, isSilent: true)
            quiet.scene = intelligence.update(VibeIntelligenceInput(dt: dt, isSilent: true))
            if wantSpectrum {
                let dec = vibeDecay(dt, tau: 0.040)
                for i in 0..<visualBars.count { visualBars[i] *= dec }
                quiet.spectrum = visualBars
            }
            publishTelemetrySnapshot(frame: quiet, dspComputeMs: 0, captureIntervalMs: Double(dt) * 1000.0)
            onTactileFrame?(quiet)
            return
        }

        // Copy latest 2048 Mid samples (plus Side ONLY when Side-FFT is enabled — Section 3.0.B #2)
        let dspStart = CACurrentMediaTime()
        ringBuffer.copyLatest(count: fftSize, midDest: &timeBuffer, sideDest: &sideTimeBuffer, includeSide: runSideFFT)
        let frame = computeTactileFrame(
            now: now,
            dt: dt,
            runVocalDSP: runVocalDSP,
            runCinemaDSP: runCinemaDSP,
            runSideFFT: runSideFFT,
            runRingtoneDSP: runRingtoneDSP,
            isLiveMic: isMic,
            liveMicFilter: micFilter,
            pendingClap: latchedClap,
            currentVisual: currentVisual,
            computeSpectrum: wantSpectrum
        )
        let dspMs = max(0, (CACurrentMediaTime() - dspStart) * 1000.0)
        publishTelemetrySnapshot(frame: frame, dspComputeMs: dspMs, captureIntervalMs: Double(dt) * 1000.0)
        onTactileFrame?(frame)
    }

    // MARK: - Single-Pass V5 Tactile & Optical DSP Kernel

    private func computeTactileFrame(
        now: CFTimeInterval,
        dt: Float,
        runVocalDSP: Bool,
        runCinemaDSP: Bool,
        runSideFFT: Bool,
        runRingtoneDSP: Bool,
        isLiveMic: Bool,
        liveMicFilter: LiveMicFilterMode,
        pendingClap: Float,
        currentVisual: DSPVisualMode,
        computeSpectrum: Bool
    ) -> TactileFrame {
        // 1. Primary 2048-pt Mid FFT (+ magnitudes only if Vocal/Cinema/Visualizer needs bin mags)
        let needMag2048 = runVocalDSP || runCinemaDSP
        computeSpectrum2048(source: timeBuffer, powerDest: &power2048, magDest: &magnitudes, needMag: needMag2048)

        // Conditional Side-FFT elision (Section 3.0.B #2): skipped in Bass Only, Subtle, Beat Pulse!
        var sideComputed = false
        if runSideFFT {
            computeSpectrum2048(source: sideTimeBuffer, powerDest: &sidePower2048, magDest: &sideMagnitudes, needMag: needMag2048)
            sideComputed = true
        }

        // #100 Fast 10.7 ms (512-pt) latest-tail FFT for ultra-low-lag kick/snare/clap transients
        computeFastPower512(source2048: timeBuffer, powerDest: &fastPower512)

        let halfN = fftSize / 2
        let binHz = sampleRate / Double(fftSize) // ~23.4375 Hz at 48 kHz
        let fastHalfN = fastFFTSize / 2
        let fastBinHz = sampleRate / Double(fastFFTSize) // ~93.75 Hz at 48 kHz

        func binRange(_ loHz: Double, _ hiHz: Double) -> Range<Int> {
            let lo = max(1, Int(floor(loHz / binHz)))
            let hi = min(halfN - 1, max(lo + 1, Int(ceil(hiHz / binHz))))
            return lo..<hi
        }

        func fastBinRange(_ loHz: Double, _ hiHz: Double) -> Range<Int> {
            let lo = max(1, Int(floor(loHz / fastBinHz)))
            let hi = min(fastHalfN - 1, max(lo + 1, Int(ceil(hiHz / fastBinHz))))
            return lo..<hi
        }

        // 2. Fast-path Intrinsic Ringtone DSP when an incoming call is ringing
        if runRingtoneDSP {
            let ringRange = binRange(250, 3600)
            let rawRing = powerBandRMS(power2048, ringRange) * 1.85
            if rawRing > ringtoneAgcPeak {
                ringtoneAgcPeak += (rawRing - ringtoneAgcPeak) * vibeAlpha(dt, tau: 0.058)
            } else {
                ringtoneAgcPeak = max(0.015, ringtoneAgcPeak * vibeDecay(dt, tau: 1.25))
            }
            let ringNorm = min(1.0, rawRing / max(ringtoneAgcPeak, 0.015))
            ringtoneAvg += (ringNorm - ringtoneAvg) * vibeAlpha(dt, tau: 0.066)
            let ringDelta = max(0, ringNorm - prevRingtoneVal) * (0.010 / dt)
            prevRingtoneVal = ringNorm

            var ringOnset: Float = 0
            if (now - lastRingtoneOnsetTime) > 0.055,
               ringNorm > 0.16,
               ringNorm > ringtoneAvg * 1.18 || ringDelta > 0.10 {
                ringOnset = min(1.0, (ringNorm - ringtoneAvg * 0.55) * 1.55 + ringDelta * 0.90)
                lastRingtoneOnsetTime = now
            }

            var cNum = 0.0, cDen = 0.0
            for b in ringRange {
                let w = Double(power2048[b])
                cNum += w * (Double(b) * binHz)
                cDen += w
            }
            if cDen > 1e-10 {
                let hz = max(250.0, min(3200.0, cNum / cDen))
                let norm = Float((log2(hz) - log2(250.0)) / (log2(3200.0) - log2(250.0)))
                smoothRingtoneCentroid += (norm - smoothRingtoneCentroid) * vibeAlpha(dt, tau: 0.028)
            }

            if computeSpectrum {
                let halfBars = visualBars.count / 2
                for offset in 0...halfBars {
                    let frac = Float(offset) / Float(halfBars)
                    let lo = 250.0 * pow(13.0, Double(frac))
                    let hi = 250.0 * pow(13.0, Double(min(1.0, frac + 0.14)))
                    let bar = min(1.0, powf(powerBandRMS(power2048, binRange(lo, hi)) / max(ringtoneAgcPeak, 0.015) * 1.4, 0.85))
                    let target = max(bar, offset <= 3 ? ringOnset * (1.0 - frac * 1.2) : 0)
                    let cur = visualBars[halfBars + offset]
                    let nextVal = cur + (target - cur) * vibeAlpha(dt, tau: target > cur ? 0.012 : 0.036)
                    visualBars[halfBars + offset] = nextVal
                    visualBars[halfBars - offset] = nextVal
                }
            }

            var frame = TactileFrame(measuredDt: dt, sampleRateHz: rawSampleRate, spectrum: computeSpectrum ? visualBars : TactileFrame.emptySpectrum, isSilent: false)
            frame.ringtoneEnergy = vibeSanitizeFloat(ringNorm, min: 0, max: 1)
            frame.ringtoneCentroidNorm = vibeSanitizeFloat(smoothRingtoneCentroid, min: 0, max: 1, fallback: 0.5)
            frame.ringtoneOnset = vibeSanitizeFloat(ringOnset, min: 0, max: 1)
            return frame
        }

        // 3. Low-end, rhythmic, mid-harmony & fast 10.7 ms transient bands (SIMD vDSP_sve)
        let subRange    = binRange(28, 86)
        let kickRange   = binRange(86, 175)
        let rhythmRange = binRange(175, 420)
        let midRange    = binRange(240, 2200)

        let rawSub    = powerBandRMS(power2048, subRange) * 2.15
        let rawKick   = powerBandRMS(power2048, kickRange) * 2.00
        let rawRhythm = powerBandRMS(power2048, rhythmRange) * 1.50
        let rawMid    = powerBandRMS(power2048, midRange) * 1.75

        // #100 Fast 10.7 ms latest-tail transient bands:
        // Use >= 280 Hz (>= 3 full cycles in 512 samples) for fast kick beater detection so sustained
        // 40–75 Hz 808 sub-bass NEVER aliases into bin 1 (93.75 Hz) and causes false machine-gun kick triggers!
        let fastKickRaw   = powerBandRMS(fastPower512, fastBinRange(280, 950)) * 1.45
        let fastSubRaw    = powerBandRMS(fastPower512, fastBinRange(35, 110)) * 2.00

        let fastAGC = (now <= fastAGCUntilTime) // #101 track-skip fast AGC re-center
        let midRelTau: Float = fastAGC ? 0.14 : 2.85
        if rawMid > midAgcPeak {
            midAgcPeak += (rawMid - midAgcPeak) * vibeAlpha(dt, tau: 0.095)
        } else {
            midAgcPeak = max(0.014, midAgcPeak * vibeDecay(dt, tau: midRelTau))
        }
        let midHarmonyNorm = min(1.0, rawMid / max(midAgcPeak, 0.014))

        // Bass centroid + #94 Phase-Vocoder < 1.5 Hz 808 Pitch Precision
        let bassRange = binRange(32, 165)
        var weightedFreq = 0.0
        var weightSum = 0.0
        for b in bassRange {
            let w = Double(power2048[b])
            weightedFreq += w * (Double(b) * binHz)
            weightSum += w
        }
        if weightSum > 1e-10 {
            let instantCentroid = weightedFreq / weightSum
            smoothCentroidHz += (instantCentroid - smoothCentroidHz) * Double(vibeAlpha(dt, tau: 0.040))
        }

        // #94 Phase-Vocoder + 3-point log-parabolic sub-bass / 808 pitch (32–130 Hz)
        let lo808 = max(1, Int(floor(30.0 / binHz)))
        let hi808 = min(min(halfN - 2, 14), max(lo808 + 1, Int(ceil(138.0 / binHz))))
        var peak808Bin = lo808
        var peak808Pow: Float = 0
        for b in lo808...hi808 where power2048[b] > peak808Pow {
            peak808Pow = power2048[b]
            peak808Bin = b
        }

        var raw808Hz = Double(peak808Bin) * binHz
        if peak808Pow > 1e-9 {
            // 3-point log-magnitude parabolic peak interpolation (accurate even on Frame 0)
            let pL = log(Double(max(power2048[max(1, peak808Bin - 1)], 1e-12)))
            let pC = log(Double(max(power2048[peak808Bin], 1e-12)))
            let pR = log(Double(max(power2048[min(halfN - 1, peak808Bin + 1)], 1e-12)))
            let denom = pL - 2.0 * pC + pR
            if abs(denom) > 1e-8 {
                let delta = max(-0.5, min(0.5, 0.5 * (pL - pR) / denom))
                raw808Hz = (Double(peak808Bin) + delta) * binHz
            }
            // Phase-vocoder Δφ / Δt refinement when stationary bin spans consecutive hops
            let curPhase = atan2(Double(imag2048[peak808Bin]), Double(real2048[peak808Bin]))
            if hasPrevLowPhase && prevPeak808Bin == peak808Bin && peak808Bin < prevLowPhase.count && dt >= 0.002 && dt <= 0.040 {
                let expected = 2.0 * .pi * (Double(peak808Bin) * binHz) * Double(dt)
                let rawDelta = curPhase - prevLowPhase[peak808Bin] - expected
                let wrapped = atan2(sin(rawDelta), cos(rawDelta))
                let pvHz = Double(peak808Bin) * binHz + wrapped / (2.0 * .pi * Double(dt))
                if pvHz.isFinite && abs(pvHz - Double(peak808Bin) * binHz) < binHz * 0.72 {
                    raw808Hz = pvHz
                }
            }
        }
        // Snapshot low-bin phases for next hop
        let phaseCount = min(prevLowPhase.count, halfN)
        for b in 0..<phaseCount {
            prevLowPhase[b] = atan2(Double(imag2048[b]), Double(real2048[b]))
        }
        hasPrevLowPhase = true
        prevPeak808Bin = peak808Bin

        // #69 Log-drum rapid per-hit downward pitch bend (150 -> 75 Hz)
        if prev808RawHz > 105.0 && raw808Hz < prev808RawHz - 12.0 && raw808Hz >= 55.0 {
            logDrumGlideHzOut = max(60.0, min(150.0, raw808Hz))
        } else {
            logDrumGlideHzOut *= Double(vibeDecay(dt, tau: 0.09))
            if logDrumGlideHzOut < 58.0 { logDrumGlideHzOut = 0 }
        }
        prev808RawHz = raw808Hz

        // Fold 32–130 Hz cleanly into Force Touch 60–115 Hz resonance + thin-bass restoration
        let folded808 = raw808Hz < 58.0 ? (raw808Hz * 2.0) : raw808Hz
        let clamped808 = max(60.0, min(115.0, folded808))
        smooth808Hz += (clamped808 - smooth808Hz) * Double(vibeAlpha(dt, tau: 0.025))

        let deepSubPow = powerBandRMS(power2048, binRange(30, 62))
        let upperBassPow = powerBandRMS(power2048, binRange(62, 130))
        let thinBassRestoration: Float = upperBassPow > 0.004
            ? min(1.0, max(0.0, (upperBassPow - deepSubPow * 1.45) / max(upperBassPow, 1e-5)))
            : 0

        // AA-4 & #93 Dual-stage dt-invariant AGC: hold V4's rock-steady 2.75 s release across active grooves
        // (zero inter-beat pumping!) and only accelerate recovery after >= 0.65 s of genuine post-drop quiet.
        let combinedLow = max(rawSub, max(rawKick, rawRhythm * 0.85))
        if combinedLow > agcPeak {
            quietPostDropElapsed = 0.0
            agcPeak += (combinedLow - agcPeak) * vibeAlpha(dt, tau: 0.095)
        } else {
            if combinedLow < agcPeak * 0.35 {
                quietPostDropElapsed = min(2.0, quietPostDropElapsed + dt)
            } else {
                quietPostDropElapsed = 0.0
            }
            let genuinePostDropVerse = quietPostDropElapsed >= 0.55
            let relTau: Float = fastAGC ? 0.12 : (genuinePostDropVerse ? 0.95 : 2.75)
            agcPeak = max(0.016, agcPeak * vibeDecay(dt, tau: relTau))
        }

        let normFactor = 1.0 / max(agcPeak, 0.016)
        let subNorm    = min(1.0, rawSub * normFactor)
        // Keep kickNorm on the clean 2048-point 86–175 Hz band (exact V4 23.4 Hz resolution — zero 808 bleed!)
        let kickNorm   = min(1.0, rawKick * normFactor)
        let fastKickNorm = min(1.0, fastKickRaw * normFactor)
        let rhythmNorm = min(1.0, rawRhythm * normFactor)

        // #78 Sub-Bass Tightness (crest factor: sharp staccato kick vs smooth sustained 808)
        let subTightRaw = fastSubRaw / max(rawSub, 1e-5)
        let subBassTightness = min(1.0, max(0.0, (subTightRaw - 0.85) / 1.35))

        subAvg    += (subNorm - subAvg) * vibeAlpha(dt, tau: 0.16)
        kickAvg   += (kickNorm - kickAvg) * vibeAlpha(dt, tau: 0.095)
        rhythmAvg += (rhythmNorm - rhythmAvg) * vibeAlpha(dt, tau: 0.095)

        let kickDelta = max(0, kickNorm - prevKickVal) * (0.010 / dt)
        let fastKickDelta = max(0, fastKickNorm - prevFastKickVal) * (0.010 / dt)
        // Fast 10.7 ms beater assist ONLY amplifies genuine rising 2048-point kick transients (never sustained 808s!)
        let fastAssistDelta: Float = (kickDelta > 0.035 && kickNorm > kickAvg * 1.12) ? (fastKickDelta * 0.65) : 0.0
        let effectiveKickDelta = max(kickDelta, fastAssistDelta)
        let rhythmDelta = max(0, rhythmNorm - prevRhythmVal) * (0.010 / dt)
        prevKickVal = kickNorm
        prevFastKickVal = fastKickNorm
        prevRhythmVal = rhythmNorm

        // #65 Rock/Metal Double-Kick dynamic 52 ms cooldown strictly above 155 BPM
        let kickCooldown: CFTimeInterval = beatGrid.currentBPM > 155.0 ? 0.052 : 0.090
        var kickOnset: Float = 0
        if (now - lastKickOnsetTime) > kickCooldown,
           kickNorm > 0.21,
           kickNorm > kickAvg * 1.24 || (effectiveKickDelta > 0.088 && kickNorm > 0.28) {
            kickOnset = min(1.0, (kickNorm - kickAvg * 0.62) * 1.62 + effectiveKickDelta * 0.95)
            lastKickOnsetTime = now
        }

        // Studio Accessory DSP inputs (#15, #16, #17, #92, #122, #65–#70)
        let hatBandNorm    = min(1.0, powerBandRMS(power2048, binRange(2800, 6000)) * 2.2 / max(midAgcPeak, 0.012))
        let crashBandNorm  = min(1.0, powerBandRMS(power2048, binRange(3500, 10000)) * 2.0 / max(midAgcPeak, 0.012))
        let snareBodyNorm  = min(1.0, powerBandRMS(power2048, binRange(180, 280)) * 1.8 * normFactor)
        let snapBandNorm   = min(1.0, powerBandRMS(fastPower512, fastBinRange(1200, 4200)) * 2.1 / max(midAgcPeak, 0.012))
        let chordBandNorm  = min(1.0, powerBandRMS(power2048, binRange(180, 900)) * 1.8 / max(midAgcPeak, 0.014))
        let crunchBandNorm = min(1.0, powerBandRMS(power2048, binRange(420, 1400)) * 1.8 / max(midAgcPeak, 0.014))
        let pluckBandNorm  = min(1.0, powerBandRMS(power2048, binRange(140, 650)) * 1.8 / max(midAgcPeak, 0.014))
        let padSubNorm     = min(1.0, powerBandRMS(power2048, binRange(66, 130)) * 2.0 * normFactor)

        // #16 Single-pass Side/Mid stereo width (0 when Side-FFT elided)
        let widthRatio: Float
        if sideComputed {
            let midE = powerBandTotal(power2048, binRange(240, 3200))
            let sideE = powerBandTotal(sidePower2048, binRange(240, 3200))
            widthRatio = sideE / max(midE, 1e-5)
        } else {
            widthRatio = 0
        }

        // Fast rhythm onset fused with #92 Snare-Wire & Clap Spectral Flux
        var rhythmOnset: Float = 0
        if (now - lastRhythmOnsetTime) > 0.075,
           rhythmNorm > 0.20,
           rhythmNorm > rhythmAvg * 1.26 || (rhythmDelta > 0.080 && rhythmNorm > 0.25) {
            rhythmOnset = min(1.0, (rhythmNorm - rhythmAvg * 0.65) * 1.52 + rhythmDelta * 0.88)
            lastRhythmOnsetTime = now
        }

        // #68 Phonk / Dubstep / Hardstyle Brickwall Flux (strictly when kickAvg > 0.68)
        var brickwallFlux: Float = 0
        if kickAvg > 0.68 {
            let bwRange = binRange(200, 2600)
            var bwNum = 0.0, bwDen = 0.0
            for b in bwRange {
                let w = Double(power2048[b])
                bwNum += w * (Double(b) * binHz)
                bwDen += w
            }
            if bwDen > 1e-9 {
                let cHz = bwNum / bwDen
                let shift = abs(log2(max(100.0, cHz) / max(100.0, prevBrickwallCentroid))) / Double(dt)
                prevBrickwallCentroid += (cHz - prevBrickwallCentroid) * Double(vibeAlpha(dt, tau: 0.08))
                brickwallFlux = min(1.0, max(0.0, Float(shift - 1.2) * 0.35))
            }
        }

        // 3a. Rolling ~2.5 s Energy-Contrast Drop-Bloom Detector (dt-invariant AA-4 / #93)
        let macroEnergy = min(1.0, subNorm * 0.48 + kickNorm * 0.36 + midHarmonyNorm * 0.16)
        shortDropEnergy += (macroEnergy - shortDropEnergy) * vibeAlpha(dt, tau: 0.078)
        longDropBaseline += (macroEnergy - longDropBaseline) * vibeAlpha(dt, tau: 2.50)
        dropWarmupFrames = min(120, dropWarmupFrames + 1)

        if dropWarmupFrames >= 45,
           (now - lastDropBloomTime) > 1.35,
           shortDropEnergy > 0.44,
           shortDropEnergy > max(0.08, longDropBaseline) * 1.65,
           (kickOnset > 0.22 || subNorm > 0.54) {
            let ratio = shortDropEnergy / max(0.08, longDropBaseline)
            dropBloomValue = min(1.0, max(0.45, (ratio - 1.48) * 0.92))
            lastDropBloomTime = now
        } else {
            dropBloomValue *= vibeDecay(dt, tau: 0.45)
            if dropBloomValue < 0.005 { dropBloomValue = 0 }
        }

        // 3a-mic. Live Mic Broadband Clap / Desk-Tap (#35) / Beatbox & Room Instrument (#121)
        var clapOnset: Float = 0
        var clapBrightness: Float = 0.5
        var beatboxSnap: Float = 0
        var roomInstrumentHz: Double = 0
        if isLiveMic {
            let broadbandRaw = powerBandRMS(fastPower512, fastBinRange(250, 4500)) * 2.2
            let broadbandNorm = min(1.0, broadbandRaw / max(midAgcPeak, 0.012))
            let broadbandDelta = max(0, broadbandNorm - prevMicBroadband) * (0.010 / dt)
            prevMicBroadband = broadbandNorm

            let selfEcho = vibeLink?.isTapticSelfEchoWindow(at: now) ?? false // #107
            if !selfEcho && (now - lastClapOnsetTime) > 0.14 {
                if pendingClap >= 0.30 && (broadbandDelta > 0.09 || broadbandNorm > 0.36) {
                    clapOnset = min(1.0, max(pendingClap, broadbandDelta * 1.35))
                    lastClapOnsetTime = now
                } else if broadbandDelta > 0.32 && broadbandNorm > 0.48 {
                    clapOnset = min(1.0, broadbandDelta * 1.45)
                    lastClapOnsetTime = now
                }
            }

            // #35 Desk-tap brightness: low woody palm thud (120–450 Hz) vs sharp knuckle/nail tick (1.2–4.5 kHz)
            if clapOnset > 0.05 {
                let woodLow = powerBandTotal(power2048, binRange(120, 450))
                let snapHi  = powerBandTotal(power2048, binRange(1200, 4500))
                clapBrightness = min(1.0, max(0.0, snapHi / max(woodLow + snapHi, 1e-5)))
            }

            // #121 Beatbox snap & room harmonic instrument lock (octave-folded into 60–150 Hz)
            beatboxSnap = (!selfEcho && broadbandDelta > 0.22 && clapBrightness > 0.45)
                ? min(1.0, broadbandDelta * 1.2)
                : 0
            let instRange = binRange(65, 440)
            var iBestBin = instRange.lowerBound
            var iBestPow: Float = 0
            var iSumPow: Float = 0
            for b in instRange {
                let p = power2048[b]
                iSumPow += p
                if p > iBestPow { iBestPow = p; iBestBin = b }
            }
            let iMean = iSumPow / Float(max(1, instRange.count))
            if iBestPow > iMean * 4.5 && iBestPow > 1e-6 {
                var hz = Double(iBestBin) * binHz
                while hz > 150.0 { hz *= 0.5 }
                while hz < 60.0  { hz *= 2.0 }
                roomInstrumentHz = max(60.0, min(150.0, hz))
            }
        }

        // 3b. CINEMA IMAX / DUALSENSE ENGINE (#102 Broadband Action + #103 P/B Plosive Rejection)
        var cinemaLFENorm: Float = 0
        var cinemaImpactNorm: Float = 0
        var cinemaDialogMaskOut: Float = 1.0

        if runCinemaDSP {
            let lfeRange    = binRange(26, 78)
            let impactRange = binRange(45, 155)
            let speechRange = binRange(260, 3200)
            let actionRange = binRange(155, 3800)

            let lfeEnergy    = powerBandTotal(power2048, lfeRange)
            let impactEnergy = powerBandTotal(power2048, impactRange)
            let actionMidE   = powerBandTotal(power2048, actionRange)
            let actionSideE  = sideComputed ? powerBandTotal(sidePower2048, actionRange) : 0

            // Center-panned dialog total energy (Wiener Mid/Side in 260–3,200 Hz)
            var speechSqSum: Float = 0
            for b in speechRange {
                let midP = power2048[b]
                let sideP = sideComputed ? sidePower2048[b] : 0
                let wiener = max(0.0, (midP - 1.15 * sideP) / (midP + 1e-12))
                speechSqSum += midP * wiener
            }
            let dialogEnergy = sqrtf(speechSqSum)

            // #103 Podcast P/B plosive rejection: brief (< 70 ms) center-mono < 78 Hz pop inside speech
            let lfeSideE = sideComputed ? powerBandTotal(sidePower2048, lfeRange) : 0
            let lfeIsCenterMono = lfeSideE < lfeEnergy * 0.14
            if lfeEnergy > 0.015 && lfeIsCenterMono && dialogEnergy > 0.014 {
                plosiveHoldTime += dt
            } else {
                plosiveHoldTime = 0
            }
            let isPlosivePop = lfeIsCenterMono && dialogEnergy > 0.014 && plosiveHoldTime < 0.070 && (dialogEnergy / max(lfeEnergy, 1e-5)) > 0.75

            let effectiveLFE = isPlosivePop ? 0.0 : lfeEnergy

            let cinemaPeakDrive = max(effectiveLFE * 1.25, impactEnergy * 0.95)
            if cinemaPeakDrive > cinemaAgcPeak {
                cinemaAgcPeak += (cinemaPeakDrive - cinemaAgcPeak) * vibeAlpha(dt, tau: 0.078)
            } else {
                cinemaAgcPeak = max(0.095, cinemaAgcPeak * vibeDecay(dt, tau: 6.5))
            }

            let rawLFEGate      = effectiveLFE / max(cinemaAgcPeak, 0.095)
            let rawImpactScaled = impactEnergy / max(cinemaAgcPeak, 0.095)

            let dialogToLFE    = dialogEnergy / max(effectiveLFE, 1e-5)
            let dialogToImpact = dialogEnergy / max(impactEnergy, 1e-5)
            let hasRealLFE     = effectiveLFE > 0.032 && dialogToLFE < 1.85
            let hasLowImpact   = impactEnergy > 0.045 && dialogToImpact < 0.72 && effectiveLFE > 0.014

            // #102 Broadband / stereo action transients (gunshots, sword clashes, punches on YouTube)
            let actionBroadband = actionMidE + actionSideE * 1.35
            let actionDelta = max(0, actionBroadband - cinemaBroadbandPrev) * (0.010 / dt)
            cinemaBroadbandPrev += (actionBroadband - cinemaBroadbandPrev) * vibeAlpha(dt, tau: 0.045)
            let actionStereoWide = actionSideE / max(actionMidE, 1e-5) > 0.28
            let hasBroadbandAction = actionStereoWide && actionDelta > 0.075 && actionBroadband > cinemaAgcPeak * 0.55

            let isPureDialog = !hasRealLFE && !hasLowImpact && !hasBroadbandAction && (dialogEnergy > 0.015 || dialogToLFE > 1.85)

            let targetDialogGate: Float = isPureDialog ? 0.0 : 1.0
            smoothDialogGate += (targetDialogGate - smoothDialogGate) * vibeAlpha(dt, tau: targetDialogGate > smoothDialogGate ? 0.008 : 0.018)
            cinemaDialogMaskOut = smoothDialogGate

            let lfeAboveFloor = max(0.0, rawLFEGate - 0.12) / 0.88
            cinemaLFENorm = min(1.0, lfeAboveFloor * smoothDialogGate)

            let broadbandImpactBoost: Float = hasBroadbandAction ? min(0.85, actionDelta * 3.8) : 0
            let gatedImpact = max(rawImpactScaled * smoothDialogGate, broadbandImpactBoost)
            cinemaImpactAvg += (gatedImpact - cinemaImpactAvg) * vibeAlpha(dt, tau: 0.12)
            let impactDelta = max(0, gatedImpact - prevCinemaImpact) * (0.010 / dt)
            prevCinemaImpact = gatedImpact

            if (now - lastCinemaImpactTime) > 0.075,
               (smoothDialogGate > 0.55 || hasBroadbandAction),
               gatedImpact > 0.18,
               gatedImpact > cinemaImpactAvg * 1.30 || (impactDelta > 0.12 && gatedImpact > 0.24) {
                cinemaImpactNorm = min(1.0, (gatedImpact - cinemaImpactAvg * 0.48) * 1.55 + impactDelta * 1.05)
                lastCinemaImpactTime = now
            }
        }

        // 4. VELVET VOICE V5 (#95 75–680 Hz + #96 Dual-Formant Vocal-vs-Synth Rejection + AA-1 dynamic binRange)
        var vocalNorm: Float = 0
        var syllableOnset: Float = 0
        var vocalTonality: Float = 0
        var isVoiced: Bool = false
        var consonantEnergy: Float = 0
        var consonantHz: Double = 2050.0
        var outF1Amp: Float = 0.55
        var outF2Amp: Float = 0.45
        let outF3Amp: Float = 0.0

        if runVocalDSP {
            computeLatestMagnitudes1024(source2048: timeBuffer, into: &vocalMidMag1024)
            computeLatestMagnitudes1024(source2048: sideTimeBuffer, into: &vocalSideMag1024)

            let evalHalf = evalFFTSize / 2
            let acfHalf  = acfFFTSize / 2
            let phonemeBinHz = sampleRate / Double(vocalFFTSize)
            let fsEff = phonemeBinHz * Double(acfFFTSize) // ~12,000 Hz at 48 kHz

            acfReal512[0] = 0
            for b in 1..<evalHalf {
                let freq = Double(b) * binHz
                if freq < 140.0 || freq > 5600.0 {
                    centerVocalFine[b] = 0
                    acfReal512[b] = 0
                    continue
                }
                let m = magnitudes[b]
                let midP = power2048[b]
                let sideP = sideComputed ? sidePower2048[b] : 0
                let wiener = max(0.0, (midP - 1.25 * sideP) / (midP + 1e-12))
                var bp: Float = 1.0
                if freq < 210.0 { bp = Float((freq - 140.0) / 70.0) }
                else if freq > 4600.0 { bp = Float((5600.0 - freq) / 1000.0) }
                let v = m * sqrtf(wiener) * bp
                centerVocalFine[b] = v
                acfReal512[b] = (freq <= 3200.0) ? (v * v) : 0
            }

            var maxPhonemePow: Float = 0
            for b in 0..<acfHalf {
                let freq = Double(b) * phonemeBinHz
                if freq < 140.0 || freq > 5600.0 {
                    centerVocalPhoneme[b] = 0
                    continue
                }
                let m = vocalMidMag1024[b]
                let s = vocalSideMag1024[b]
                let midP = m * m
                let wiener = max(0.0, (midP - 1.25 * s * s) / (midP + 1e-12))
                var bp: Float = 1.0
                if freq < 210.0 { bp = Float((freq - 140.0) / 70.0) }
                else if freq > 4800.0 { bp = Float((5600.0 - freq) / 800.0) }
                let v = m * sqrtf(wiener) * bp
                centerVocalPhoneme[b] = v
                let p = v * v
                if p > maxPhonemePow { maxPhonemePow = p }
            }

            // #95 Extended 75–680 Hz Boersma Hann-Normalized Pitch ACF + Harmonic-minus-Valley Comb
            inversePower512ToACF(into: &pitchACF512)
            let acfZero = max(pitchACF512[0], 1e-12)
            let minLag = max(4, Int(floor(fsEff / 680.0)))
            let maxLag = min(evalHalf - 8, Int(ceil(fsEff / 75.0)))

            var bestPitchHz = trackedF0
            var bestACFPeak: Float = 0
            var bestCombinedPitchScore: Float = -1

            if minLag < maxLag {
                for lag in minLag...maxLag {
                    let rawR = pitchACF512[lag] / acfZero
                    let hannNorm = Float(max(0.35, Self.hannWindowACF(Double(lag) / Double(evalFFTSize))))
                    let r = max(0, min(1.0, rawR / hannNorm))
                    let candF0 = fsEff / Double(lag)

                    var harmPeakSum: Float = 0
                    var valleySum: Float = 0
                    let startH = candF0 < 165.0 ? 2 : 1
                    for h in startH...6 {
                        let hFreq = candF0 * Double(h)
                        if hFreq > 3200.0 { break }
                        let hb = Int((hFreq / binHz).rounded())
                        if hb >= 2 && hb < evalHalf - 2 {
                            let hPeak = max(centerVocalFine[hb], max(centerVocalFine[hb - 1], centerVocalFine[hb + 1]))
                            let w = 1.0 / sqrtf(Float(h))
                            harmPeakSum += hPeak * w

                            let vb = Int(((hFreq + candF0 * 0.5) / binHz).rounded())
                            if vb >= 2 && vb < evalHalf - 2 {
                                let vVal = min(centerVocalFine[vb], 0.5 * (centerVocalFine[vb - 1] + centerVocalFine[vb + 1]))
                                valleySum += vVal * w
                            }
                        }
                    }
                    let combContrast = max(0, (harmPeakSum - 0.85 * valleySum) / max(harmPeakSum + valleySum, 1e-6))
                    let octDist = abs(log2(candF0 / max(75.0, trackedF0)))
                    let continuity: Float = wasVoicedPrev ? Float(1.0 / (1.0 + octDist * 0.22)) : 1.0
                    let score = (r * 0.62 + combContrast * 0.38) * continuity

                    if score > bestCombinedPitchScore {
                        bestCombinedPitchScore = score
                        bestACFPeak = r
                        var refinedLag = Double(lag)
                        if lag > minLag && lag < maxLag {
                            let l = pitchACF512[lag - 1], c = pitchACF512[lag], ri = pitchACF512[lag + 1]
                            let denom = l - 2.0 * c + ri
                            if abs(denom) > 1e-8 {
                                refinedLag += max(-0.5, min(0.5, Double(0.5 * (l - ri) / denom)))
                            }
                        }
                        bestPitchHz = fsEff / refinedLag
                    }
                }
            }

            // 4c. Pre-Emphasized (0.94 tilt) 21.3 ms Phoneme LPC (Order 14)
            let lpcFloor = maxPhonemePow * 1e-5
            acfReal256[0] = lpcFloor
            for b in 1..<acfHalf {
                let v = centerVocalPhoneme[b]
                let f = Double(b) * phonemeBinHz
                let peSq = Float(1.0 + 0.94 * 0.94 - 2.0 * 0.94 * cos(2.0 * .pi * f / max(8000.0, fsEff)))
                acfReal256[b] = (v * v * peSq) + lpcFloor
            }
            inversePower256ToACF(into: &lpcACF)

            for k in 0...lpcOrder { lpcR[k] = Double(lpcACF[k]) }
            for k in 0...lpcOrder { lpcA[k] = 0 }
            lpcA[0] = 1.0

            var lpcValid = false
            if lpcR[0] > 1e-11 {
                lpcR[0] *= 1.0005
                var err = lpcR[0]
                for i in 1...lpcOrder {
                    var acc = lpcR[i]
                    for j in 1..<i { acc += lpcA[j] * lpcR[i - j] }
                    let kRefl = max(-0.985, min(0.985, -acc / max(err, 1e-12)))
                    lpcNextA[0] = 1.0
                    for j in 1..<i { lpcNextA[j] = lpcA[j] + kRefl * lpcA[i - j] }
                    lpcNextA[i] = kRefl
                    for j in 0...i { lpcA[j] = lpcNextA[j] }
                    err *= max(1e-9, 1.0 - kRefl * kRefl)
                }
                lpcValid = err > 0
            }

            // AA-1 fix: dynamic binRange(210, 4030) instead of hardcoded b >= 9 && b < 172
            let lpcScanLo = max(1, Int(floor(210.0 / binHz)))
            let lpcScanHi = min(evalHalf, Int(ceil(4030.0 / binHz)))
            var maxLPC: Float = 1e-6
            if lpcValid, let fftSetup512 {
                for i in 0..<evalFFTSize { lpcAPad512[i] = 0 }
                for i in 0...lpcOrder { lpcAPad512[i] = Float(lpcA[i]) }

                evalReal512.withUnsafeMutableBufferPointer { rb in
                    evalImag512.withUnsafeMutableBufferPointer { ib in
                        var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                        lpcAPad512.withUnsafeBytes { raw in
                            vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(evalHalf))
                        }
                        vDSP_fft_zrip(fftSetup512, &split, 1, log2EvalN, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &lpcMagSq512, 1, vDSP_Length(evalHalf))
                    }
                }
                for b in 0..<evalHalf {
                    let v = 1.0 / sqrtf(max(lpcMagSq512[b], 1e-8))
                    lpcEnvelope[b] = v
                    if b >= lpcScanLo && b < lpcScanHi && v > maxLPC { maxLPC = v }
                }
            } else {
                for b in 0..<evalHalf {
                    lpcEnvelope[b] = centerVocalFine[b]
                    if b >= lpcScanLo && b < lpcScanHi && centerVocalFine[b] > maxLPC { maxLPC = centerVocalFine[b] }
                }
            }

            // 4d. Pre-Emphasized Harmonic-Comb Vocal Sieve (#95 75–680 Hz)
            for b in 0..<evalHalf { harmonicEnvelope[b] = 0 }
            let clampedPitch = max(75.0, min(680.0, bestPitchHz))
            var prevHarmBin = -1
            var prevHarmVal: Float = 0
            var maxHarm: Float = 1e-6

            for k in 1...24 {
                let hFreq = clampedPitch * Double(k)
                if hFreq > 4100.0 { break }
                if hFreq < 200.0 { continue }
                let hb = Int((hFreq / binHz).rounded())
                guard hb >= 2 && hb < evalHalf - 2 else { continue }
                let rawH = max(centerVocalFine[hb], max(centerVocalFine[hb - 1], centerVocalFine[hb + 1]))
                let peGain = sqrtf(Float(1.0 + 0.94 * 0.94 - 2.0 * 0.94 * cos(2.0 * .pi * hFreq / max(8000.0, fsEff))))
                let hVal = rawH * peGain
                if hVal > maxHarm { maxHarm = hVal }

                if prevHarmBin >= 0 && hb > prevHarmBin {
                    let span = Float(hb - prevHarmBin)
                    for fill in prevHarmBin...hb {
                        let t = Float(fill - prevHarmBin) / span
                        harmonicEnvelope[fill] = prevHarmVal * (1.0 - t) + hVal * t
                    }
                } else {
                    harmonicEnvelope[hb] = hVal
                }
                prevHarmBin = hb
                prevHarmVal = hVal
            }

            let useHarmonicFusion = bestACFPeak > 0.25
            let invLPC = 1.0 / maxLPC
            let invHarm = 1.0 / maxHarm
            for b in 0..<evalHalf {
                let lpcN = lpcEnvelope[b] * invLPC
                if useHarmonicFusion {
                    let harmN = harmonicEnvelope[b] * invHarm
                    fusedFormantEnvelope[b] = lpcN * 0.58 + harmN * 0.42
                } else {
                    fusedFormantEnvelope[b] = lpcN
                }
            }

            let formants = extractOrderedFormants(binHz: binHz, pitchHz: clampedPitch)
            let rawF1Hz = formants.f1Hz
            let rawF1Amp = formants.f1Amp
            let rawF2Hz = formants.f2Hz
            let rawF2Amp = formants.f2Amp
            let rawF3Hz = formants.f3Hz

            let tonalRange = binRange(260, 2900)
            var peakBin: Float = 0, meanBin: Float = 0
            for b in tonalRange {
                let m = centerVocalFine[b]
                if m > peakBin { peakBin = m }
                meanBin += m
            }
            meanBin /= Float(max(1, tonalRange.count))
            let crestRatio = peakBin / max(meanBin, 1e-6)
            vocalTonality = min(1.0, max(0.0, (crestRatio - 1.70) / 3.3))

            func phonemeBandRMS(_ loHz: Double, _ hiHz: Double) -> Float {
                let lo = max(1, Int(floor(loHz / phonemeBinHz)))
                let hi = min(acfHalf - 1, max(lo + 1, Int(ceil(hiHz / phonemeBinHz))))
                var s: Float = 0
                for b in lo..<hi { s += centerVocalPhoneme[b] * centerVocalPhoneme[b] }
                return sqrtf(s / Float(max(1, hi - lo)))
            }

            let vocalHalf1024 = vocalFFTSize / 2
            let sibLoBin = max(1, Int(floor(2600.0 / phonemeBinHz)))
            let sibHiBin = min(vocalHalf1024 - 1, Int(ceil(8200.0 / phonemeBinHz)))
            var sibSumSq: Float = 0
            var sibCentroidNum = 0.0
            var sibCentroidDen = 0.0
            for b in sibLoBin..<sibHiBin {
                let m = vocalMidMag1024[b]
                let s = vocalSideMag1024[b]
                let midP = m * m
                let wiener = max(0.0, (midP - 1.35 * s * s) / (midP + 1e-12))
                let centerSibSq = midP * wiener
                sibSumSq += centerSibSq
                let freq = Double(b) * phonemeBinHz
                sibCentroidNum += Double(centerSibSq) * freq
                sibCentroidDen += Double(centerSibSq)
            }
            let rawSibilantCenter = sqrtf(sibSumSq / Float(max(1, sibHiBin - sibLoBin))) * 1.45

            let vowelCore  = phonemeBandRMS(220, 950)
            let vowelForm2 = phonemeBandRMS(950, 2650)
            let upperHarsh = phonemeBandRMS(3400, 5400)
            let cymLoBin = max(1, Int(floor(4200.0 / phonemeBinHz)))
            let cymHiBin = min(vocalHalf1024 - 1, Int(ceil(11000.0 / phonemeBinHz)))
            var cymSqSum: Float = 0
            for b in cymLoBin..<cymHiBin {
                let sv = vocalSideMag1024[b]
                cymSqSum += sv * sv
            }
            let rawWideCymbal = sqrtf(cymSqSum / Float(max(1, cymHiBin - cymLoBin))) * 1.45

            let combinedVocalRaw = vowelCore * 0.48 + vowelForm2 * 0.98
            let cymbalRatio = rawWideCymbal / max(combinedVocalRaw + rawSibilantCenter * 0.5, 1e-5)

            var drumRejectMask: Float = 0.16 + 0.84 * max(vocalTonality, min(1.0, bestACFPeak * 1.45))
            if cymbalRatio > 1.65 { drumRejectMask *= 0.35 }
            if (rhythmOnset > 0.28 || kickOnset > 0.30) && vocalTonality < 0.40 && bestACFPeak < 0.24 {
                drumRejectMask *= 0.16
            }

            // #96 Dual-Formant Vocal-vs-Synth Rejection:
            // Reject single-tone pure sine drones (missing F2 resonance) and buzzy un-sculpted saw/square
            // synth leads whose 3.4–5.4 kHz energy overpowers natural vocal formant roll-off.
            let f2Ratio = rawF2Amp / max(rawF1Amp, 1e-5)
            let hasDualFormant = (rawF2Hz - rawF1Hz >= 210.0) && (f2Ratio > 0.05) && (vowelForm2 > 0.0005 || vowelCore > 0.001)
            let isBuzzySynthLead = upperHarsh > (vowelCore + vowelForm2) * 0.95 && bestACFPeak > 0.55
            if !hasDualFormant { drumRejectMask *= 0.30 }
            if isBuzzySynthLead { drumRejectMask *= 0.35 }

            let vocalClean = combinedVocalRaw * drumRejectMask
            if vocalClean > vocalAgcPeak {
                vocalAgcPeak += (vocalClean - vocalAgcPeak) * vibeAlpha(dt, tau: 0.066)
            } else {
                vocalAgcPeak = max(0.008, vocalAgcPeak * vibeDecay(dt, tau: 2.2))
            }

            vocalNorm = min(1.0, vocalClean / max(vocalAgcPeak, 0.008))
            vocalAvg += (vocalNorm - vocalAvg) * vibeAlpha(dt, tau: 0.095)
            let vocalDelta = max(0, vocalNorm - prevVocalVal) * (0.010 / dt)
            prevVocalVal = vocalNorm

            let sibilantNorm = min(1.0, (rawSibilantCenter / max(vocalAgcPeak, 0.012)) * 0.82)
            let consonantDelta = max(0, sibilantNorm - prevConsonantVal) * (0.010 / dt)
            prevConsonantVal = sibilantNorm

            let sibilanceToVowelRatio = rawSibilantCenter / max(vowelCore + vowelForm2 * 0.62, 1e-5)
            let recentVocalContext = (now - lastVoicedVocalTime) < 0.38
            let cleanSpeechStart = (cymbalRatio < 0.25 && rawSibilantCenter > 0.005)
            let allowConsonant = (cymbalRatio < 0.85) && (recentVocalContext || cleanSpeechStart)

            let isUnvoicedConsonant = allowConsonant && (
                (sibilanceToVowelRatio > 0.54 && sibilantNorm > 0.14 && bestACFPeak < 0.50) ||
                (consonantDelta > 0.13 && sibilantNorm > 0.18 && bestACFPeak < 0.38)
            )

            isVoiced = !isUnvoicedConsonant && (bestACFPeak > 0.24 || vocalTonality > 0.34) && vocalNorm > 0.055
            if isVoiced { lastVoicedVocalTime = now }

            if isUnvoicedConsonant || (!isVoiced && allowConsonant && sibilantNorm > 0.15) {
                consonantEnergy = min(1.0, sibilantNorm + consonantDelta * 0.42)
                if sibCentroidDen > 1e-10 {
                    let realCentroid = max(2600.0, min(8200.0, sibCentroidNum / sibCentroidDen))
                    let t = (realCentroid - 2600.0) / (8200.0 - 2600.0)
                    consonantHz = 1650.0 + t * 690.0
                }
            }

            if vocalNorm > 0.055 {
                let cF0 = max(75.0, min(680.0, bestPitchHz)) // #95 expanded range
                let cF1 = max(235.0, min(920.0, rawF1Hz))
                let softF2: Double = rawF2Hz <= 2020.0
                    ? max(620.0, rawF2Hz)
                    : (2020.0 + 300.0 * tanh((rawF2Hz - 2020.0) / 480.0))
                let cF2 = max(620.0, min(2320.0, softF2))
                let cF3 = max(1750.0, min(2400.0, rawF3Hz))

                if isVoiced && !wasVoicedPrev {
                    if bestACFPeak > 0.22 { medF0.reset(cF0); trackedF0 = cF0 }
                    medF1.reset(cF1); trackedF1 = cF1
                    medF2.reset(cF2); trackedF2 = cF2
                    medF3.reset(cF3); trackedF3 = cF3
                } else {
                    if bestACFPeak > 0.22 { trackedF0 = medF0.push(cF0) }
                    trackedF1 = medF1.push(cF1)
                    trackedF2 = medF2.push(cF2)
                    trackedF3 = medF3.push(cF3)
                }
            }
            wasVoicedPrev = isVoiced

            let ampSum = max(rawF1Amp + rawF2Amp, 1e-6)
            outF1Amp = rawF1Amp / ampSum
            outF2Amp = rawF2Amp / ampSum

            if (now - lastSyllableOnsetTime) > 0.065,
               vocalNorm > 0.14,
               vocalNorm > vocalAvg * 1.16 || (vocalDelta > 0.08 && vocalNorm > 0.20) {
                syllableOnset = min(1.0, (vocalNorm - vocalAvg * 0.54) * 1.52 + vocalDelta * 0.90)
                lastSyllableOnsetTime = now
            }
        }

        // 4g. Live Mic Speech Gate (`.musicAndClaps` filters casual talking out of bass/beat/drop)
        var effectiveSub = subNorm
        var effectiveKick = kickNorm
        var effectiveKickOnset = kickOnset
        var effectiveRhythmOnset = rhythmOnset
        if isLiveMic && liveMicFilter == .musicAndClaps && !runVocalDSP {
            let speechMid = powerBandTotal(power2048, binRange(280, 2800))
            let lowPunch = powerBandTotal(power2048, binRange(35, 160))
            if speechMid > lowPunch * 2.1 && clapOnset < 0.15 {
                let damp: Float = 0.18
                effectiveSub *= damp
                effectiveKick *= damp
                effectiveKickOnset *= damp
                effectiveRhythmOnset *= damp
            }
        }

        // 5. Integrated V5 Trackers: StudioAccessoryDSP, BeatGridTracker, DropAndDynamics, Vibrato & VibeIntelligence
        let studioOut = studioDSP.update(StudioAccessoryInput(
            dt: dt,
            hatBandNorm: hatBandNorm,
            crashBandNorm: crashBandNorm,
            snareBodyNorm: snareBodyNorm,
            snapBandNorm: snapBandNorm,
            chordBandNorm: chordBandNorm,
            crunchBandNorm: crunchBandNorm,
            pluckBandNorm: pluckBandNorm,
            padSubNorm: padSubNorm,
            widthRatio: widthRatio,
            voicedGate: isVoiced ? max(vocalTonality, 0.5) : 0,
            kickOnset: effectiveKickOnset,
            rhythmOnset: effectiveRhythmOnset,
            kickEnv: kickAvg,
            kickNorm: effectiveKick,
            bpm: beatGrid.currentBPM
        ))

        // Fuse #92 snareFlux into rhythmOnset with shared refractory lock so crisp trap/pop snares
        // trigger cleanly once per hit without double-firing on adjacent 10 ms ticks!
        let snareContribution: Float
        if effectiveRhythmOnset > 0 {
            snareContribution = studioOut.snareFlux * 0.92
        } else if (now - lastRhythmOnsetTime) > 0.075 && studioOut.snareFlux > 0.22 {
            snareContribution = studioOut.snareFlux * 0.92
            lastRhythmOnsetTime = now
        } else {
            snareContribution = 0
        }
        let fusedRhythmOnset = min(1.0, max(effectiveRhythmOnset, snareContribution))
        let fusedRhythmEnergy = min(1.0, max(rhythmNorm, studioOut.snareFlux * 0.75))

        let beatOut = beatGrid.update(
            now: now,
            dt: dt,
            beatOnset: max(effectiveKickOnset, fusedRhythmOnset * 0.65),
            offbeatOnset: max(studioOut.hiHatShimmer, fusedRhythmOnset)
        )

        let highBandNorm = min(1.0, powerBandRMS(power2048, binRange(2000, 8000)) * 2.0 / max(midAgcPeak, 0.012))
        let dropOut = dropDynamics.update(DropDynamicsInput(
            now: now,
            dt: dt,
            highBandNorm: highBandNorm,
            subNorm: effectiveSub,
            kickNorm: effectiveKick,
            macroEnergy: macroEnergy,
            bassCentroidHz: smoothCentroidHz,
            beatConfidence: beatOut.beatConfidence,
            beatPhase: beatOut.beatPhase,
            dropBloom: dropBloomValue
        ))

        let vibratoOut = vibratoTracker.update(now: now, dt: dt, pitchHz: trackedF0, voiced: isVoiced)

        // Lightweight dialog estimate for VibeIntelligence even when Cinema DSP is OFF
        let intelDialogMask: Float
        if runCinemaDSP {
            intelDialogMask = cinemaDialogMaskOut
        } else {
            let speechE = powerBandTotal(power2048, binRange(260, 3000))
            let lowE = powerBandTotal(power2048, binRange(28, 150))
            let ratio = speechE / max(lowE, 1e-5)
            intelDialogMask = (ratio > 2.4 && effectiveKick < 0.20) ? 0.15 : 1.0
        }

        let scene = intelligence.update(VibeIntelligenceInput(
            dt: dt,
            subBass: effectiveSub,
            kickAvg: kickAvg,
            kickOnset: effectiveKickOnset,
            rhythmEnergy: fusedRhythmEnergy,
            vocalEnergy: runVocalDSP ? vocalNorm : (1.0 - intelDialogMask) * midHarmonyNorm,
            vocalTonality: vocalTonality,
            cinemaLFE: runCinemaDSP ? cinemaLFENorm : (powerBandTotal(power2048, binRange(26, 78)) / max(agcPeak, 0.04)),
            cinemaDialogMask: intelDialogMask,
            stereoWidth: studioOut.stereoWidth,
            harmonicWarmth: studioOut.harmonicWarmth,
            onsetDensity: beatOut.onsetDensity,
            guitarCrunch: studioOut.guitarCrunch,
            orchestralSwell: studioOut.orchestralSwell,
            ambientDriftRaw: studioOut.ambientDriftRaw,
            climaxLift: dropOut.climaxLift,
            beatBPM: beatOut.beatBPM,
            isSilent: false
        ))

        // Apply strict VibeIntelligence genre-isolation gates (#65–#70, Section 3.0 #4)
        let gatedGuitarCrunch = studioOut.guitarCrunch * scene.rockMetalWeight
        let gatedOrchestralSwell = studioOut.orchestralSwell * scene.orchestralWeight
        let gatedPluck = studioOut.pluckOnset * (1.0 - min(1.0, effectiveKickOnset * 2.0))
        var gatedAmbientDrift: Float = 0
        if scene.ambientWeight > 0.05 && studioOut.ambientDriftRaw > 0.05 {
            ambientLFOPhase += Double(dt) * 0.75 * 2.0 * .pi // 0.75 Hz organic drift (0.4–1.2 Hz band)
            if ambientLFOPhase > 2.0 * .pi { ambientLFOPhase -= 2.0 * .pi }
            let lfo = Float(0.5 + 0.5 * sin(ambientLFOPhase))
            gatedAmbientDrift = min(1.0, studioOut.ambientDriftRaw * scene.ambientWeight * (0.45 + 0.55 * lfo))
        }

        // 6. Symmetrical 21-bar visualizer (ONLY when popover open -> 0 allocs when closed!)
        if computeSpectrum {
            let halfBars = visualBars.count / 2
            let centerIdx = halfBars
            for offset in 0...halfBars {
                let frac = Float(offset) / Float(halfBars)
                let target: Float

                switch currentVisual {
                case .lyrics:
                    let lo = 220.0 * pow(17.5, Double(frac))
                    let hi = 220.0 * pow(17.5, Double(min(1.0, frac + 0.12)))
                    let loB = max(1, Int(floor(lo / binHz)))
                    let hiB = min(centerVocalFine.count - 1, max(loB + 1, Int(ceil(hi / binHz))))
                    var s: Float = 0
                    for b in loB..<hiB { s += centerVocalFine[b] * centerVocalFine[b] }
                    let rawBar = sqrtf(s / Float(max(1, hiB - loB))) / max(vocalAgcPeak, 0.009) * 1.38
                    let shaped = min(1.0, powf(max(0, rawBar), 0.78))
                    target = max(shaped, offset <= 3 ? max(syllableOnset, consonantEnergy * 0.7) * (1.0 - frac * 1.25) : 0)

                case .fullSong:
                    if offset <= 3 {
                        let subFrac = Float(offset) / 4.0
                        let lo = 28.0 * pow(7.0, Double(subFrac))
                        let hi = 28.0 * pow(7.0, Double(min(1.0, subFrac + 0.28)))
                        let rawBar = powerBandRMS(power2048, binRange(lo, hi)) * normFactor * 1.65
                        target = max(min(1.0, powf(max(0, rawBar), 0.85)), effectiveKickOnset * (1.0 - subFrac * 0.55))
                    } else {
                        let vocFrac = Float(offset - 4) / Float(max(1, halfBars - 4))
                        let lo = 240.0 * pow(14.5, Double(vocFrac))
                        let hi = 240.0 * pow(14.5, Double(min(1.0, vocFrac + 0.18)))
                        let loB = max(1, Int(floor(lo / binHz)))
                        let hiB = min(centerVocalFine.count - 1, max(loB + 1, Int(ceil(hi / binHz))))
                        var s: Float = 0
                        for b in loB..<hiB { s += centerVocalFine[b] * centerVocalFine[b] }
                        let rawBar = sqrtf(s / Float(max(1, hiB - loB))) / max(vocalAgcPeak, 0.009) * 1.32
                        target = max(min(1.0, powf(max(0, rawBar), 0.82)), syllableOnset * 0.58)
                    }

                case .cinema:
                    let lo = 28.0 * pow(14.0, Double(frac))
                    let hi = 28.0 * pow(14.0, Double(min(1.0, frac + 0.14)))
                    let rawBar = powerBandRMS(power2048, binRange(lo, hi)) / max(cinemaAgcPeak, 0.048) * 1.45 * cinemaDialogMaskOut
                    let shaped = min(1.0, powf(max(0, rawBar), 0.88))
                    target = max(shaped, offset <= 4 ? max(cinemaImpactNorm, cinemaLFENorm * 0.85) * (1.0 - frac * 1.3) : 0)

                case .bass, .ringtone:
                    let lo = 28.0 * pow(22.0, Double(frac))
                    let hi = 28.0 * pow(22.0, Double(min(1.0, frac + 0.11)))
                    let rawBar = powerBandRMS(power2048, binRange(lo, hi)) * normFactor * (1.85 - frac * 0.55)
                    let shaped = min(1.0, powf(max(0, rawBar), 0.85))
                    target = max(shaped, offset <= 3 ? effectiveKickOnset * (1.0 - frac * 1.5) : 0)
                }

                let rightIdx = centerIdx + offset
                let leftIdx  = centerIdx - offset
                let current  = visualBars[rightIdx]
                let nextVal = current + (target - current) * vibeAlpha(dt, tau: target > current ? 0.013 : 0.045)
                visualBars[rightIdx] = nextVal
                visualBars[leftIdx]  = nextVal
            }
        }

        return TactileFrame(
            subBass: vibeSanitizeFloat(effectiveSub, min: 0, max: 1),
            kickEnergy: vibeSanitizeFloat(effectiveKick, min: 0, max: 1),
            kickAvg: vibeSanitizeFloat(kickAvg, min: 0, max: 1),
            rhythmEnergy: vibeSanitizeFloat(fusedRhythmEnergy, min: 0, max: 1),
            midHarmony: vibeSanitizeFloat(midHarmonyNorm, min: 0, max: 1),
            kickOnset: vibeSanitizeFloat(effectiveKickOnset, min: 0, max: 1),
            rhythmOnset: vibeSanitizeFloat(fusedRhythmOnset, min: 0, max: 1),
            bassCentroidHz: vibeSanitizeDouble(smoothCentroidHz, min: 30, max: 220, fallback: 78),
            dropBloom: vibeSanitizeFloat(dropBloomValue, min: 0, max: 1),
            clapOnset: vibeSanitizeFloat(clapOnset, min: 0, max: 1),
            isLiveMic: isLiveMic,
            isCalibratingMic: false,
            cinemaLFE: vibeSanitizeFloat(cinemaLFENorm, min: 0, max: 1),
            cinemaImpact: vibeSanitizeFloat(cinemaImpactNorm, min: 0, max: 1),
            cinemaDialogMask: vibeSanitizeFloat(cinemaDialogMaskOut, min: 0, max: 1, fallback: 1),
            vocalEnergy: vibeSanitizeFloat(vocalNorm, min: 0, max: 1),
            syllableOnset: vibeSanitizeFloat(syllableOnset, min: 0, max: 1),
            vocalTonality: vibeSanitizeFloat(vocalTonality, min: 0, max: 1),
            vocalPitchHz: vibeSanitizeDouble(trackedF0, min: 75, max: 680, fallback: 165),
            isVoiced: isVoiced,
            consonantEnergy: vibeSanitizeFloat(consonantEnergy, min: 0, max: 1),
            consonantHz: vibeSanitizeDouble(consonantHz, min: 1650, max: 2380, fallback: 2050),
            f1Hz: vibeSanitizeDouble(trackedF1, min: 235, max: 950, fallback: 500),
            f2Hz: vibeSanitizeDouble(trackedF2, min: 620, max: 2320, fallback: 1550),
            f3Hz: vibeSanitizeDouble(trackedF3, min: 1750, max: 2400, fallback: 2350),
            f1Amp: vibeSanitizeFloat(outF1Amp, min: 0, max: 1, fallback: 0.55),
            f2Amp: vibeSanitizeFloat(outF2Amp, min: 0, max: 1, fallback: 0.45),
            f3Amp: vibeSanitizeFloat(outF3Amp, min: 0, max: 1, fallback: 0),
            ringtoneEnergy: 0,
            ringtoneCentroidNorm: 0.5,
            ringtoneOnset: 0,
            beatBPM: vibeSanitizeDouble(beatOut.beatBPM, min: 0, max: 220, fallback: 0),
            beatPhase: vibeSanitizeFloat(beatOut.beatPhase, min: 0, max: 1),
            isDownbeat: beatOut.isDownbeat,
            beatConfidence: vibeSanitizeFloat(beatOut.beatConfidence, min: 0, max: 1),
            onsetDensity: vibeSanitizeFloat(beatOut.onsetDensity, min: 0, max: 1),
            swingRatio: vibeSanitizeFloat(beatOut.swingRatio, min: 0.5, max: 0.72, fallback: 0.5),
            countdownPulse: vibeSanitizeFloat(dropOut.countdownPulse, min: 0, max: 1),
            riserTension: vibeSanitizeFloat(dropOut.riserTension, min: 0, max: 1),
            preDropSilence: dropOut.preDropSilence,
            tapeStopDive: vibeSanitizeFloat(dropOut.tapeStopDive, min: 0, max: 1),
            climaxLift: vibeSanitizeFloat(dropOut.climaxLift, min: 0, max: 1),
            cymbalSatinTail: vibeSanitizeFloat(studioOut.cymbalSatinTail, min: 0, max: 1),
            melodic808Hz: vibeSanitizeDouble(smooth808Hz, min: 60, max: 115, fallback: 78),
            thinBassRestoration: vibeSanitizeFloat(thinBassRestoration, min: 0, max: 1),
            subBassTightness: vibeSanitizeFloat(subBassTightness, min: 0, max: 1),
            hiHatShimmer: vibeSanitizeFloat(studioOut.hiHatShimmer, min: 0, max: 1),
            stereoWidth: vibeSanitizeFloat(studioOut.stereoWidth, min: 0, max: 1),
            harmonicWarmth: vibeSanitizeFloat(studioOut.harmonicWarmth, min: 0, max: 1),
            vibratoWave: vibeSanitizeFloat(vibratoOut, min: -1, max: 1),
            clapBrightness: vibeSanitizeFloat(clapBrightness, min: 0, max: 1, fallback: 0.5),
            snareFlux: vibeSanitizeFloat(studioOut.snareFlux, min: 0, max: 1),
            guitarCrunch: vibeSanitizeFloat(gatedGuitarCrunch, min: 0, max: 1),
            orchestralSwell: vibeSanitizeFloat(gatedOrchestralSwell, min: 0, max: 1),
            pluckOnset: vibeSanitizeFloat(gatedPluck, min: 0, max: 1),
            brickwallFlux: vibeSanitizeFloat(brickwallFlux, min: 0, max: 1),
            logDrumGlideHz: vibeSanitizeDouble(logDrumGlideHzOut, min: 0, max: 150, fallback: 0),
            ambientDrift: vibeSanitizeFloat(gatedAmbientDrift, min: 0, max: 1),
            roomInstrumentHz: vibeSanitizeDouble(roomInstrumentHz, min: 0, max: 150, fallback: 0),
            beatboxSnap: vibeSanitizeFloat(beatboxSnap, min: 0, max: 1),
            scene: scene,
            measuredDt: dt,
            activeBluetoothDelayMs: 0,
            sampleRateHz: rawSampleRate,
            spectrum: computeSpectrum ? visualBars : TactileFrame.emptySpectrum,
            isSilent: false
        )
    }

    private func emitState(_ state: CaptureState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }
}
