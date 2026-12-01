// AudioAnalyzer.swift
// VibePAD — System Audio Capture (Core Audio Process Taps), vDSP Bass/Beat/Vocal-Formant DSP,
// Event-Driven Call Activity Monitor, and Event-Driven Headphones/Output Route Monitor.
//
// Captures stereo live playing macOS audio (Spotify, Apple Music, YouTube, etc.) without virtual
// drivers using macOS 14.2+ Core Audio Process Taps, runs a 2048-point Hann-windowed vDSP FFT
// (with zero-allocation Mid/Side F1/F2 vocal formant tracking for Lyrics & Full Song), auto-sleeps
// on silence (~2.5 s), and monitors mic & headphone route changes via CoreAudio listeners with zero polling.

import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import QuartzCore

// MARK: - Capture & Visualizer Modes

enum CaptureState: Equatable {
    case stopped
    case active
    case sleeping
    case error(String)
}

enum DSPVisualMode: Int {
    case bass = 0
    case lyrics = 1
    case fullSong = 2
}

// MARK: - Lock-Free Stereo Mid/Side Ring Buffer (Zero Allocations in IOProc)

private final class StereoMidSideRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private var midStorage: [Float]
    private var sideStorage: [Float]
    private var writeIndex: Int = 0
    private var lock = os_unfair_lock()

    init(powerOfTwoCapacity: Int) {
        self.capacity = powerOfTwoCapacity
        self.mask = powerOfTwoCapacity - 1
        self.midStorage = [Float](repeating: 0, count: powerOfTwoCapacity)
        self.sideStorage = [Float](repeating: 0, count: powerOfTwoCapacity)
    }

    @discardableResult
    func pushMono(samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sumSq: Float = 0

        os_unfair_lock_lock(&lock)
        var idx = writeIndex
        for i in 0..<count {
            let s = samples[i]
            let pos = idx & mask
            midStorage[pos] = s
            sideStorage[pos] = 0
            sumSq += s * s
            idx += 1
        }
        writeIndex = idx
        os_unfair_lock_unlock(&lock)

        return sqrtf(sumSq / Float(count))
    }

    @discardableResult
    func pushInterleaved(samples: UnsafePointer<Float>, frames: Int, channels: Int) -> Float {
        guard frames > 0, channels > 0 else { return 0 }
        var sumSq: Float = 0

        os_unfair_lock_lock(&lock)
        var idx = writeIndex
        if channels >= 2 {
            for f in 0..<frames {
                let base = f * channels
                let l = samples[base]
                let r = samples[base + 1]
                let mid = (l + r) * 0.5
                let side = (l - r) * 0.5
                let pos = idx & mask
                midStorage[pos] = mid
                sideStorage[pos] = side
                sumSq += (l * l + r * r) * 0.5
                idx += 1
            }
        } else {
            for f in 0..<frames {
                let s = samples[f]
                let pos = idx & mask
                midStorage[pos] = s
                sideStorage[pos] = 0
                sumSq += s * s
                idx += 1
            }
        }
        writeIndex = idx
        os_unfair_lock_unlock(&lock)

        return sqrtf(sumSq / Float(frames))
    }

    @discardableResult
    func pushNonInterleavedStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) -> Float {
        guard frames > 0 else { return 0 }
        var sumSq: Float = 0

        os_unfair_lock_lock(&lock)
        var idx = writeIndex
        for f in 0..<frames {
            let l = left[f]
            let r = right[f]
            let mid = (l + r) * 0.5
            let side = (l - r) * 0.5
            let pos = idx & mask
            midStorage[pos] = mid
            sideStorage[pos] = side
            sumSq += (l * l + r * r) * 0.5
            idx += 1
        }
        writeIndex = idx
        os_unfair_lock_unlock(&lock)

        return sqrtf(sumSq / Float(frames))
    }

    func copyLatest(count: Int, midDest: inout [Float], sideDest: inout [Float], includeSide: Bool) {
        guard count <= capacity, midDest.count >= count else { return }
        os_unfair_lock_lock(&lock)
        let start = writeIndex - count
        if includeSide && sideDest.count >= count {
            for i in 0..<count {
                let pos = (start + i) & mask
                midDest[i] = midStorage[pos]
                sideDest[i] = sideStorage[pos]
            }
        } else {
            for i in 0..<count {
                midDest[i] = midStorage[(start + i) & mask]
            }
        }
        os_unfair_lock_unlock(&lock)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        for i in 0..<capacity {
            midStorage[i] = 0
            sideStorage[i] = 0
        }
        writeIndex = 0
        os_unfair_lock_unlock(&lock)
    }
}

// MARK: - Event-Driven Call Activity Monitor (CoreAudio, Zero Polling)

/// Detects active calls (FaceTime, Zoom, Discord, Meet, Slack, etc.) via CoreAudio's
/// `kAudioDevicePropertyDeviceIsRunningSomewhere` on the default input device.
final class CallActivityMonitor: @unchecked Sendable {
    var onCallStateChange: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.vibepad.callmonitor", qos: .utility)
    private var isMonitoring: Bool = false
    private var watchedInputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var runningListener: AudioObjectPropertyListenerBlock?
    private var lastReportedState: Bool = false

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.startInternal()
        }
    }

    func stop() {
        queue.sync { [weak self] in
            self?.stopInternal()
        }
    }

    private func startInternal() {
        guard !isMonitoring else { return }
        isMonitoring = true

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebindDefaultInputDevice()
        }
        defaultInputListener = defBlock
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            queue,
            defBlock
        )

        rebindDefaultInputDevice()
    }

    private func stopInternal() {
        guard isMonitoring else { return }
        isMonitoring = false

        detachRunningListener()

        if let defBlock = defaultInputListener {
            var defaultAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultAddr,
                queue,
                defBlock
            )
            defaultInputListener = nil
        }

        if lastReportedState {
            lastReportedState = false
            DispatchQueue.main.async { [weak self] in
                self?.onCallStateChange?(false)
            }
        }
    }

    private func rebindDefaultInputDevice() {
        guard isMonitoring else { return }
        detachRunningListener()

        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &devID
        )

        guard status == noErr, devID != kAudioObjectUnknown else {
            publishState(false)
            return
        }

        watchedInputDeviceID = devID

        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let runBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.checkCurrentInputRunningState()
        }
        runningListener = runBlock
        _ = AudioObjectAddPropertyListenerBlock(devID, &runAddr, queue, runBlock)

        checkCurrentInputRunningState()
    }

    private func detachRunningListener() {
        if let runBlock = runningListener, watchedInputDeviceID != kAudioObjectUnknown {
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(watchedInputDeviceID, &runAddr, queue, runBlock)
        }
        runningListener = nil
        watchedInputDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    private func checkCurrentInputRunningState() {
        guard isMonitoring, watchedInputDeviceID != kAudioObjectUnknown else {
            publishState(false)
            return
        }

        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(watchedInputDeviceID, &runAddr, 0, nil, &size, &isRunning)
        publishState(status == noErr && isRunning != 0)
    }

    private func publishState(_ active: Bool) {
        guard active != lastReportedState else { return }
        lastReportedState = active
        DispatchQueue.main.async { [weak self] in
            self?.onCallStateChange?(active)
        }
    }
}

// MARK: - Event-Driven Headphone / External Output Route Monitor (CoreAudio, Zero Polling)

/// Distinguishes MacBook built-in speakers from wired headphones, AirPods, Bluetooth headsets,
/// USB DACs, or external outputs using event-driven CoreAudio property listeners.
final class OutputRouteMonitor: @unchecked Sendable {
    var onHeadphonesStateChange: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.vibepad.outputroute", qos: .utility)
    private var isMonitoring: Bool = false
    private var watchedOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var dataSourceListener: AudioObjectPropertyListenerBlock?
    private var lastReportedHeadphones: Bool?

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.startInternal()
        }
    }

    func stop() {
        queue.sync { [weak self] in
            self?.stopInternal()
        }
    }

    private func startInternal() {
        guard !isMonitoring else { return }
        isMonitoring = true
        lastReportedHeadphones = nil

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebindDefaultOutputDevice()
        }
        defaultOutputListener = defBlock
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            queue,
            defBlock
        )

        rebindDefaultOutputDevice()
    }

    private func stopInternal() {
        guard isMonitoring else { return }
        isMonitoring = false
        detachDataSourceListener()

        if let defBlock = defaultOutputListener {
            var defaultAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultAddr,
                queue,
                defBlock
            )
            defaultOutputListener = nil
        }
        lastReportedHeadphones = nil
    }

    private func rebindDefaultOutputDevice() {
        guard isMonitoring else { return }
        detachDataSourceListener()

        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &devID
        )

        guard status == noErr, devID != kAudioObjectUnknown else {
            publish(false)
            return
        }

        watchedOutputDeviceID = devID

        // Watch kAudioDevicePropertyDataSource so 3.5mm jack plug/unplug on combined built-in devices fires instantly
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &dsAddr) {
            let dsBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.evaluateCurrentOutput()
            }
            dataSourceListener = dsBlock
            _ = AudioObjectAddPropertyListenerBlock(devID, &dsAddr, queue, dsBlock)
        }

        evaluateCurrentOutput()
    }

    private func detachDataSourceListener() {
        if let dsBlock = dataSourceListener, watchedOutputDeviceID != kAudioObjectUnknown {
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(watchedOutputDeviceID, &dsAddr, queue, dsBlock)
        }
        dataSourceListener = nil
        watchedOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    private func evaluateCurrentOutput() {
        guard isMonitoring, watchedOutputDeviceID != kAudioObjectUnknown else {
            publish(false)
            return
        }
        publish(Self.isHeadphonesOrExternal(deviceID: watchedOutputDeviceID))
    }

    private func publish(_ connected: Bool) {
        guard lastReportedHeadphones != connected else { return }
        lastReportedHeadphones = connected
        DispatchQueue.main.async { [weak self] in
            self?.onHeadphonesStateChange?(connected)
        }
    }

    /// Synchronously checks whether the current default output device is headphones or external audio.
    static func currentDefaultIsHeadphonesOrExternal() -> Bool {
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown else {
            return false
        }
        return isHeadphonesOrExternal(deviceID: devID)
    }

    /// Classifies whether an output device is headphones / external audio (true) vs Mac built-in speakers (false).
    static func isHeadphonesOrExternal(deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }

        // 1. Check transport type: Bluetooth, USB, Thunderbolt, AirPlay, HDMI, etc. are always headphones/external
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &size, &transport) == noErr {
            if transport != kAudioDeviceTransportTypeBuiltIn {
                return true
            }
        }

        // 2. For BuiltIn devices, check DataSource ('ispk' = internal speakers, 'hdpn' = headphones)
        var dataSource: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &dsAddr),
           AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
            let internalSpeakerCode: UInt32 = 0x6973706B // 'ispk'
            return dataSource != internalSpeakerCode
        }

        // 3. Fallback for Apple Silicon built-in devices without DataSource: inspect UID / name
        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &uid) == noErr,
           let uidStr = uid?.takeRetainedValue() as String? {
            let lower = uidStr.lowercased()
            if lower.contains("headphone") { return true }
            if lower.contains("speaker") { return false }
        }

        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &name) == noErr,
           let nameStr = name?.takeRetainedValue() as String? {
            let lower = nameStr.lowercased()
            if lower.contains("headphone") || lower.contains("airpod") { return true }
            if lower.contains("speaker") { return false }
        }

        return false
    }
}

// MARK: - System Audio Analyzer & Bass / Beat / Vocal-Formant DSP

final class AudioAnalyzer: @unchecked Sendable {

    // Callbacks
    var onTactileFrame: ((TactileFrame) -> Void)?
    var onStateChange: ((CaptureState) -> Void)?

    // Core Audio Tap & Aggregate Device handles
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48_000.0
    private var usesFallbackOutputSubdevice: Bool = false
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?

    // Ring buffer & real-time state
    private let fftSize = 2048
    private let log2N: vDSP_Length = 11 // 2^11 = 2048
    private let ringBuffer = StereoMidSideRingBuffer(powerOfTwoCapacity: 16_384)
    private let dspQueue = DispatchQueue(label: "com.vibepad.dsp", qos: .userInteractive)
    private var tickTimer: DispatchSourceTimer?

    // Shared atomic state (protected by stateLock)
    private var stateLock = os_unfair_lock()
    private var isRunning: Bool = false
    private var isSleeping: Bool = false
    private var vocalModeEnabled: Bool = false
    private var visualMode: DSPVisualMode = .bass
    private var lastNonSilentTime: CFTimeInterval = 0
    private var latestInputRMS: Float = 0
    private let silenceThresholdRMS: Float = 0.0012 // ~ -58 dBFS
    private let wakeThresholdRMS: Float = 0.0016    // Hysteresis prevents chatter
    private let silenceSleepDelay: CFTimeInterval = 2.5

    // vDSP FFT reusable buffers (touched only on dspQueue — zero allocations per frame)
    private var fftSetup: FFTSetup?
    private var hannWindow: [Float]
    private var timeBuffer: [Float]
    private var sideTimeBuffer: [Float]
    private var windowedBuffer: [Float]
    private var realPart: [Float]
    private var imagPart: [Float]
    private var magnitudes: [Float]
    private var sideMagnitudes: [Float]
    private var centerVocalMagnitudes: [Float]
    private var smoothedVocalMagnitudes: [Float]

    // Adaptive AGC & onset detection state (touched only on dspQueue)
    private var agcPeak: Float = 0.04
    private var vocalAgcPeak: Float = 0.022
    private var subAvg: Float = 0.001
    private var kickAvg: Float = 0.001
    private var rhythmAvg: Float = 0.001
    private var vocalAvg: Float = 0.001
    private var prevKickVal: Float = 0
    private var prevRhythmVal: Float = 0
    private var prevVocalVal: Float = 0
    private var lastKickOnsetTime: CFTimeInterval = 0
    private var lastRhythmOnsetTime: CFTimeInterval = 0
    private var lastSyllableOnsetTime: CFTimeInterval = 0
    private var smoothCentroidHz: Double = 78.0
    private var smoothF1Hz: Double = 460.0
    private var smoothF2Hz: Double = 1450.0
    private var visualBars: [Float] = Array(repeating: 0, count: 21)

    init() {
        let halfN = fftSize / 2
        self.fftSetup                = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2))
        self.hannWindow              = [Float](repeating: 0, count: fftSize)
        self.timeBuffer              = [Float](repeating: 0, count: fftSize)
        self.sideTimeBuffer          = [Float](repeating: 0, count: fftSize)
        self.windowedBuffer          = [Float](repeating: 0, count: fftSize)
        self.realPart                = [Float](repeating: 0, count: halfN)
        self.imagPart                = [Float](repeating: 0, count: halfN)
        self.magnitudes              = [Float](repeating: 0, count: halfN)
        self.sideMagnitudes          = [Float](repeating: 0, count: halfN)
        self.centerVocalMagnitudes   = [Float](repeating: 0, count: halfN)
        self.smoothedVocalMagnitudes = [Float](repeating: 0, count: halfN)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        stop()
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    // MARK: - Configuration & Lifecycle

    /// Configures optional Mid/Side vocal formant DSP and visualizer focus for the active preset.
    func configure(vocalEnabled: Bool, visualMode: DSPVisualMode) {
        os_unfair_lock_lock(&stateLock)
        self.vocalModeEnabled = vocalEnabled
        self.visualMode = visualMode
        os_unfair_lock_unlock(&stateLock)
    }

    func start() {
        dspQueue.async { [weak self] in
            self?.startInternal()
        }
    }

    func stop() {
        dspQueue.sync { [weak self] in
            self?.stopInternal(notifyStopped: true)
        }
    }

    private func startInternal() {
        stopInternal(notifyStopped: false)

        if #available(macOS 14.2, *) {
            do {
                try setupCoreAudioProcessTap()
                resetDSPState()

                os_unfair_lock_lock(&stateLock)
                isRunning = true
                isSleeping = false
                lastNonSilentTime = CACurrentMediaTime()
                latestInputRMS = 0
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

    private func stopInternal(notifyStopped: Bool) {
        os_unfair_lock_lock(&stateLock)
        isRunning = false
        isSleeping = false
        os_unfair_lock_unlock(&stateLock)

        stopTickTimer()
        removeDefaultOutputListener()
        teardownCoreAudioTap()
        ringBuffer.clear()

        if notifyStopped {
            emitState(.stopped)
        }
    }

    // MARK: - Core Audio Process Tap Setup (Stereo, macOS 14.2+)

    @available(macOS 14.2, *)
    private func setupCoreAudioProcessTap() throws {
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "VibePAD System Audio Tap"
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
                    NSLocalizedDescriptionKey: "Audio capture permission required (OSStatus \(tapStatus)). Enable VibePAD in System Settings → Privacy & Security → System Audio Recording Only."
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
            self.sampleRate = tapFormat.mSampleRate
        } else {
            self.sampleRate = 48_000.0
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
            self.sampleRate = inputASBD.mSampleRate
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
                    self.startInternal()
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

    // MARK: - Real-Time Audio Callback (Zero Allocations)

    private func handleAudioIOBuffer(_ inputData: UnsafePointer<AudioBufferList>?) {
        guard let inputData else { return }
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !bufferList.isEmpty else { return }

        var blockRMS: Float = 0

        if bufferList.count == 1 {
            let buf = bufferList[0]
            guard let rawData = buf.mData, buf.mDataByteSize >= 4 else { return }
            let channels = max(1, Int(buf.mNumberChannels))
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frames = totalFloats / channels
            let ptr = rawData.assumingMemoryBound(to: Float.self)

            if channels == 1 {
                blockRMS = ringBuffer.pushMono(samples: ptr, count: frames)
            } else {
                blockRMS = ringBuffer.pushInterleaved(samples: ptr, frames: frames, channels: channels)
            }
        } else if bufferList.count >= 2 {
            let buf0 = bufferList[0]
            let buf1 = bufferList[1]
            if let raw0 = buf0.mData, let raw1 = buf1.mData, buf0.mDataByteSize >= 4, buf1.mDataByteSize >= 4 {
                let frames = min(Int(buf0.mDataByteSize), Int(buf1.mDataByteSize)) / MemoryLayout<Float>.size
                let ptrL = raw0.assumingMemoryBound(to: Float.self)
                let ptrR = raw1.assumingMemoryBound(to: Float.self)
                blockRMS = ringBuffer.pushNonInterleavedStereo(left: ptrL, right: ptrR, frames: frames)
            } else if let raw0 = buf0.mData, buf0.mDataByteSize >= 4 {
                let frames = Int(buf0.mDataByteSize) / MemoryLayout<Float>.size
                blockRMS = ringBuffer.pushMono(samples: raw0.assumingMemoryBound(to: Float.self), count: frames)
            }
        }

        let now = CACurrentMediaTime()
        var shouldWake = false

        os_unfair_lock_lock(&stateLock)
        latestInputRMS = blockRMS
        if isSleeping {
            if blockRMS >= wakeThresholdRMS {
                lastNonSilentTime = now
                isSleeping = false
                shouldWake = true
            }
        } else if blockRMS >= silenceThresholdRMS {
            lastNonSilentTime = now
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

    // MARK: - DSP Analysis Loop (62.5 Hz when active, 0 Hz when auto-sleeping)

    private func startTickTimer() {
        stopTickTimer()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: dspQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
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

    private func resetDSPState() {
        agcPeak = 0.04
        vocalAgcPeak = 0.022
        subAvg = 0.001
        kickAvg = 0.001
        rhythmAvg = 0.001
        vocalAvg = 0.001
        prevKickVal = 0
        prevRhythmVal = 0
        prevVocalVal = 0
        lastKickOnsetTime = 0
        lastRhythmOnsetTime = 0
        lastSyllableOnsetTime = 0
        smoothCentroidHz = 78.0
        smoothF1Hz = 460.0
        smoothF2Hz = 1450.0
        visualBars = Array(repeating: 0, count: 21)
    }

    /// Runs a Hann-windowed 2048-point real FFT using preallocated reusable vDSP buffers.
    private func computeMagnitudes(source: [Float], into dest: inout [Float]) {
        guard let fftSetup else { return }
        let halfN = fftSize / 2

        vDSP_vmul(source, 1, hannWindow, 1, &windowedBuffer, 1, vDSP_Length(fftSize))

        realPart.withUnsafeMutableBufferPointer { realBuf in
            imagPart.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                windowedBuffer.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2N, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &dest, 1, vDSP_Length(halfN))
            }
        }

        var invScale = Float(1.0 / Double(fftSize * fftSize))
        vDSP_vsmul(dest, 1, &invScale, &dest, 1, vDSP_Length(halfN))
        var count32 = Int32(halfN)
        vvsqrtf(&dest, dest, &count32)
    }

    /// Finds the strongest formant peak in `range` on `smoothedVocalMagnitudes`, gently biased toward
    /// `previousHz` for smooth vowel glides, with parabolic sub-bin interpolation.
    private func extractFormantPeak(
        in range: Range<Int>,
        binHz: Double,
        previousHz: Double
    ) -> (hz: Double, amp: Float) {
        let lo = max(2, range.lowerBound)
        let hi = min(smoothedVocalMagnitudes.count - 3, range.upperBound)
        guard lo < hi else { return (previousHz, 0) }

        var bestBin = lo
        var bestScore: Float = -1
        var bestRawAmp: Float = 0

        for b in lo..<hi {
            let v = smoothedVocalMagnitudes[b]
            guard v > 0 else { continue }
            let isLocalPeak = v >= smoothedVocalMagnitudes[b - 1] && v >= smoothedVocalMagnitudes[b + 1]
            let freq = Double(b) * binHz
            // Gentle continuity weight prevents rapid erratic octave hops across noisy frames
            let octaveDist = abs(log2(max(1.0, freq) / max(1.0, previousHz)))
            let continuity = Float(1.0 / (1.0 + octaveDist * 0.55))
            let peakBonus: Float = isLocalPeak ? 1.18 : 1.0
            let score = v * continuity * peakBonus
            if score > bestScore {
                bestScore = score
                bestBin = b
                bestRawAmp = v
            }
        }

        // Parabolic sub-bin interpolation for fluid formant glide
        let left = smoothedVocalMagnitudes[bestBin - 1]
        let center = smoothedVocalMagnitudes[bestBin]
        let right = smoothedVocalMagnitudes[bestBin + 1]
        let denom = left - 2.0 * center + right
        var offset = 0.0
        if abs(denom) > 1e-8 {
            offset = max(-0.5, min(0.5, Double(0.5 * (left - right) / denom)))
        }
        let refinedHz = (Double(bestBin) + offset) * binHz
        return (refinedHz, bestRawAmp)
    }

    private func analyzeTick() {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&stateLock)
        let running = isRunning
        let silentDuration = now - lastNonSilentTime
        let currentRMS = latestInputRMS
        let runVocalDSP = vocalModeEnabled
        let currentVisual = visualMode
        if running && !isSleeping && silentDuration >= silenceSleepDelay {
            isSleeping = true
            os_unfair_lock_unlock(&stateLock)

            stopTickTimer()
            visualBars = Array(repeating: 0, count: 21)
            onTactileFrame?(TactileFrame(isSilent: true))
            emitState(.sleeping)
            return
        }
        os_unfair_lock_unlock(&stateLock)
        guard running else { return }

        if currentRMS < silenceThresholdRMS * 0.65 && silentDuration > 0.35 {
            for i in 0..<visualBars.count { visualBars[i] *= 0.72 }
            var quiet = TactileFrame(isSilent: true)
            quiet.spectrum = visualBars
            onTactileFrame?(quiet)
            return
        }

        // 1. Copy latest 2048 Mid samples (plus Side samples only for Lyrics / Full Song)
        ringBuffer.copyLatest(count: fftSize, midDest: &timeBuffer, sideDest: &sideTimeBuffer, includeSide: runVocalDSP)
        computeMagnitudes(source: timeBuffer, into: &magnitudes)

        let halfN = fftSize / 2
        let binHz = sampleRate / Double(fftSize)

        func binRange(_ loHz: Double, _ hiHz: Double) -> Range<Int> {
            let lo = max(1, Int(floor(loHz / binHz)))
            let hi = min(halfN - 1, max(lo + 1, Int(ceil(hiHz / binHz))))
            return lo..<hi
        }

        func bandRMS(_ spec: [Float], _ range: Range<Int>) -> Float {
            var sumSq: Float = 0
            for b in range {
                let m = spec[b]
                sumSq += m * m
            }
            return sqrtf(sumSq / Float(max(1, range.count)))
        }

        // 2. Low-end & rhythmic bands (Mid channel)
        let subRange    = binRange(28, 86)
        let kickRange   = binRange(86, 175)
        let rhythmRange = binRange(175, 420)

        let rawSub    = bandRMS(magnitudes, subRange) * 2.15
        let rawKick   = bandRMS(magnitudes, kickRange) * 2.00
        let rawRhythm = bandRMS(magnitudes, rhythmRange) * 1.50

        let bassRange = binRange(32, 165)
        var weightedFreq = 0.0
        var weightSum = 0.0
        for b in bassRange {
            let w = Double(magnitudes[b] * magnitudes[b])
            weightedFreq += w * (Double(b) * binHz)
            weightSum += w
        }
        if weightSum > 1e-10 {
            let instantCentroid = weightedFreq / weightSum
            smoothCentroidHz += (instantCentroid - smoothCentroidHz) * 0.24
        }

        // 3. Adaptive Automatic Gain Control for bass/beat bands
        let combinedLow = max(rawSub, max(rawKick, rawRhythm * 0.85))
        if combinedLow > agcPeak {
            agcPeak += (combinedLow - agcPeak) * 0.13
        } else {
            agcPeak = max(0.016, agcPeak * 0.9942)
        }

        let normFactor = 1.0 / max(agcPeak, 0.016)
        let subNorm    = min(1.0, rawSub * normFactor)
        let kickNorm   = min(1.0, rawKick * normFactor)
        let rhythmNorm = min(1.0, rawRhythm * normFactor)

        // 4. Rolling local averages & crisp beat onset detectors
        subAvg    = subAvg * 0.92 + subNorm * 0.08
        kickAvg   = kickAvg * 0.86 + kickNorm * 0.14
        rhythmAvg = rhythmAvg * 0.86 + rhythmNorm * 0.14

        let kickDelta = max(0, kickNorm - prevKickVal)
        let rhythmDelta = max(0, rhythmNorm - prevRhythmVal)
        prevKickVal = kickNorm
        prevRhythmVal = rhythmNorm

        var kickOnset: Float = 0
        if (now - lastKickOnsetTime) > 0.092,
           kickNorm > 0.21,
           kickNorm > kickAvg * 1.24 || (kickDelta > 0.14 && kickNorm > 0.30) {
            kickOnset = min(1.0, (kickNorm - kickAvg * 0.62) * 1.62 + kickDelta * 0.80)
            lastKickOnsetTime = now
        }

        var rhythmOnset: Float = 0
        if (now - lastRhythmOnsetTime) > 0.082,
           rhythmNorm > 0.20,
           rhythmNorm > rhythmAvg * 1.28 || (rhythmDelta > 0.13 && rhythmNorm > 0.28) {
            rhythmOnset = min(1.0, (rhythmNorm - rhythmAvg * 0.65) * 1.52 + rhythmDelta * 0.74)
            lastRhythmOnsetTime = now
        }

        // 5. Vocal-Only Mid/Side Formant Extraction (F1, F2, Tonality & Syllable Cadence)
        //    Runs ONLY when Lyrics or Full Song is active. Zero heap allocations.
        var vocalNorm: Float = 0
        var syllableOnset: Float = 0
        var vocalTonality: Float = 0
        var outF1Amp: Float = 0.65
        var outF2Amp: Float = 0.35

        if runVocalDSP {
            computeMagnitudes(source: sideTimeBuffer, into: &sideMagnitudes)

            // Strict band-pass (280 Hz – 3.2 kHz) + aggressive Mid/Side center isolation:
            // Eliminates bass/808s (<280 Hz) and wide stereo instruments (panned guitars, pads, reverb).
            let vocalBand = binRange(280, 3200)
            let clearLo = max(0, vocalBand.lowerBound - 3)
            let clearHi = min(halfN - 1, vocalBand.upperBound + 3)

            for b in clearLo..<vocalBand.lowerBound {
                centerVocalMagnitudes[b] = 0
                smoothedVocalMagnitudes[b] = 0
            }
            for b in vocalBand.upperBound...clearHi {
                centerVocalMagnitudes[b] = 0
                smoothedVocalMagnitudes[b] = 0
            }
            for b in vocalBand {
                // Strong center extraction (0.85 side cancellation); degrades gracefully to Mid on mono tracks
                centerVocalMagnitudes[b] = max(0, magnitudes[b] - 0.85 * sideMagnitudes[b])
            }

            // 5-bin triangular spectral envelope smoothing turns pitch harmonics into clean F1/F2 vocal hills
            let smoothLo = max(2, vocalBand.lowerBound)
            let smoothHi = min(halfN - 3, vocalBand.upperBound)
            for b in smoothLo..<smoothHi {
                smoothedVocalMagnitudes[b] =
                    centerVocalMagnitudes[b - 2] * 0.10 +
                    centerVocalMagnitudes[b - 1] * 0.22 +
                    centerVocalMagnitudes[b]     * 0.36 +
                    centerVocalMagnitudes[b + 1] * 0.22 +
                    centerVocalMagnitudes[b + 2] * 0.10
            }

            // Extract F1 (280–950 Hz) and F2 (max(F1 + 240, 850) – 2900 Hz)
            let f1Range = binRange(280, 950)
            let (rawF1Hz, rawF1Amp) = extractFormantPeak(in: f1Range, binHz: binHz, previousHz: smoothF1Hz)

            let f2LowHz = max(rawF1Hz + 240.0, 850.0)
            let f2Range = binRange(f2LowHz, 2900)
            let (rawF2Hz, rawF2Amp) = extractFormantPeak(in: f2Range, binHz: binHz, previousHz: smoothF2Hz)

            // Spectral peakiness / harmonicity check across 300–2800 Hz (separates sung vowels from flat drum cracks)
            let tonalRange = binRange(300, 2800)
            var peakBin: Float = 0
            var meanBin: Float = 0
            for b in tonalRange {
                let m = centerVocalMagnitudes[b]
                if m > peakBin { peakBin = m }
                meanBin += m
            }
            meanBin /= Float(max(1, tonalRange.count))
            let crestRatio = peakBin / max(meanBin, 1e-6)
            vocalTonality = min(1.0, max(0.0, (crestRatio - 1.85) / 3.6))

            // Snare-wire / hi-hat broadband splash rejection (4.2–10.5 kHz vs vocal core)
            let f1BandEnergy = bandRMS(centerVocalMagnitudes, f1Range)
            let f2BandEnergy = bandRMS(centerVocalMagnitudes, binRange(950, 2800))
            let rawAirEnergy = bandRMS(magnitudes, binRange(4200, 10500))

            let combinedVocalRaw = f1BandEnergy * 0.52 + f2BandEnergy * 0.92
            let airRatio = rawAirEnergy / max(combinedVocalRaw, 1e-5)

            // Drum & percussion rejection gate:
            // Suppresses broadband snare cracks / kick clicks when tonality is low or hi-hat air spikes,
            // while letting sustained tonal singing glide right through over heavy drums.
            var drumRejectMask: Float = 0.12 + 0.88 * vocalTonality
            if airRatio > 1.50 {
                drumRejectMask *= 0.36
            }
            if (rhythmOnset > 0.26 || kickOnset > 0.28 || kickDelta > 0.18) && vocalTonality < 0.52 {
                drumRejectMask *= 0.18
            }

            let vocalClean = combinedVocalRaw * drumRejectMask

            // Dedicated vocal AGC with clean silence floor
            if vocalClean > vocalAgcPeak {
                vocalAgcPeak += (vocalClean - vocalAgcPeak) * 0.14
            } else {
                vocalAgcPeak = max(0.011, vocalAgcPeak * 0.9935)
            }

            vocalNorm = min(1.0, vocalClean / max(vocalAgcPeak, 0.011))
            vocalAvg = vocalAvg * 0.88 + vocalNorm * 0.12
            let vocalDelta = max(0, vocalNorm - prevVocalVal)
            prevVocalVal = vocalNorm

            // Update smooth F1/F2 trajectories whenever vocal energy is genuinely present
            if vocalNorm > 0.09 {
                smoothF1Hz += (rawF1Hz - smoothF1Hz) * 0.36
                smoothF2Hz += (rawF2Hz - smoothF2Hz) * 0.36
            }

            let ampTotal = max(rawF1Amp + rawF2Amp * 1.45, 1e-6)
            outF1Amp = rawF1Amp / ampTotal
            outF2Amp = (rawF2Amp * 1.45) / ampTotal

            // Syllabic word-start onset detector (~70 ms refractory tracks rapid rap/pop syllables cleanly)
            if (now - lastSyllableOnsetTime) > 0.070,
               vocalNorm > 0.17,
               vocalNorm > vocalAvg * 1.20 || (vocalDelta > 0.095 && vocalNorm > 0.23) {
                syllableOnset = min(1.0, (vocalNorm - vocalAvg * 0.56) * 1.48 + vocalDelta * 0.88)
                lastSyllableOnsetTime = now
            }
        }

        // 6. Symmetrical 21-bar visualizer tailored to the active preset
        let halfBars = visualBars.count / 2 // 10
        let centerIdx = halfBars
        for offset in 0...halfBars {
            let frac = Float(offset) / Float(halfBars)
            let target: Float

            switch currentVisual {
            case .lyrics:
                // Pure isolated vocal formant wave (280 Hz – 3.2 kHz)
                let lo = 280.0 * pow(11.4, Double(frac))
                let hi = 280.0 * pow(11.4, Double(min(1.0, frac + 0.12)))
                let rawBar = bandRMS(smoothedVocalMagnitudes, binRange(lo, hi)) / max(vocalAgcPeak, 0.011) * 1.30
                let gated = rawBar * (0.35 + 0.65 * vocalTonality)
                let shaped = min(1.0, powf(max(0, gated), 0.85))
                target = max(shaped, offset <= 3 ? syllableOnset * (1.0 - frac * 1.3) : 0)

            case .fullSong:
                // Center 4 pairs show deep bass/kick; outer pairs show vocal formants
                if offset <= 3 {
                    let subFrac = Float(offset) / 4.0
                    let lo = 28.0 * pow(7.0, Double(subFrac))
                    let hi = 28.0 * pow(7.0, Double(min(1.0, subFrac + 0.28)))
                    let rawBar = bandRMS(magnitudes, binRange(lo, hi)) * normFactor * 1.65
                    target = max(min(1.0, powf(max(0, rawBar), 0.85)), kickOnset * (1.0 - subFrac * 0.55))
                } else {
                    let vocFrac = Float(offset - 4) / Float(max(1, halfBars - 4))
                    let lo = 280.0 * pow(10.5, Double(vocFrac))
                    let hi = 280.0 * pow(10.5, Double(min(1.0, vocFrac + 0.18)))
                    let rawBar = bandRMS(smoothedVocalMagnitudes, binRange(lo, hi)) / max(vocalAgcPeak, 0.011) * 1.25
                    target = max(min(1.0, powf(max(0, rawBar), 0.85)), syllableOnset * 0.55)
                }

            case .bass:
                let lo = 28.0 * pow(22.0, Double(frac))
                let hi = 28.0 * pow(22.0, Double(min(1.0, frac + 0.11)))
                let rawBar = bandRMS(magnitudes, binRange(lo, hi)) * normFactor * (1.85 - frac * 0.55)
                let shaped = min(1.0, powf(max(0, rawBar), 0.85))
                target = max(shaped, offset <= 3 ? kickOnset * (1.0 - frac * 1.5) : 0)
            }

            let rightIdx = centerIdx + offset
            let leftIdx  = centerIdx - offset
            let current  = visualBars[rightIdx]
            let coeff: Float = target > current ? 0.52 : 0.20
            let nextVal = current + (target - current) * coeff
            visualBars[rightIdx] = nextVal
            visualBars[leftIdx]  = nextVal
        }

        let frame = TactileFrame(
            subBass: subNorm,
            kickEnergy: kickNorm,
            rhythmEnergy: rhythmNorm,
            kickOnset: kickOnset,
            rhythmOnset: rhythmOnset,
            bassCentroidHz: smoothCentroidHz,
            vocalEnergy: vocalNorm,
            syllableOnset: syllableOnset,
            vocalTonality: vocalTonality,
            f1Hz: smoothF1Hz,
            f2Hz: smoothF2Hz,
            f1Amp: outF1Amp,
            f2Amp: outF2Amp,
            spectrum: visualBars,
            isSilent: false
        )
        onTactileFrame?(frame)
    }

    private func emitState(_ state: CaptureState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }
}
