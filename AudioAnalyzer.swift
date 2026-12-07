// AudioAnalyzer.swift
// VibePAD V4 — Single-Pass 100 Hz CoreAudio + vDSP Acoustic Engine
//
// Powers BOTH VibeEngine (Force Touch trackpad) and VibeLightEngine (keyboard backlight) from
// ONE shared 100 Hz DSP pass — zero duplicate audio taps or FFTs:
// - System Audio Process Taps (Global, App Focus, Ringtone) + CoreAudio Live Mic Input
// - Live Mic 0.5 s automatic room noise-floor calibration & Clap / Tap-Beat trigger
// - Rolling ~2.5 s energy-contrast Drop-Bloom detector (synchronized across trackpad & keys)
// - IMAX/DualSense Cinema LFE + Active Dialog Gate & Velvet Voice 12 kHz LPC/Comb Vocal DSP
// - Zero third-party dependencies, zero hot-path allocations, strict finite sample scrubbing,
//   closed-popover spectrum bypass, and automatic silence sleep (~2.5 s).

import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import QuartzCore

// MARK: - Capture & Visualizer Modes

enum CaptureState: Equatable, Sendable {
    case stopped
    case active
    case sleeping
    case error(String)
}

enum DSPVisualMode: Int, Sendable {
    case bass = 0
    case lyrics = 1
    case fullSong = 2
    case ringtone = 3
    case cinema = 4
}

// MARK: - Zero-Allocation 3-Frame Median Filter (Exact nospeaker Glottal/Formant Stability)

private struct Median3 {
    private var a: Double
    private var b: Double
    private var c: Double

    init(_ initial: Double) {
        self.a = initial
        self.b = initial
        self.c = initial
    }

    mutating func reset(_ value: Double) {
        a = value; b = value; c = value
    }

    mutating func push(_ x: Double) -> Double {
        a = b
        b = c
        c = x
        // Branch-minimal 3-element median: kills single-frame glitches with zero step lag!
        return max(min(a, b), min(max(a, b), c))
    }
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
            let raw = samples[i]
            let s: Float = raw.isFinite ? max(-4.0, min(4.0, raw)) : 0
            let pos = idx & mask
            midStorage[pos] = s
            sideStorage[pos] = 0
            sumSq += s * s
            idx += 1
        }
        writeIndex = idx
        os_unfair_lock_unlock(&lock)

        let rms = sqrtf(sumSq / Float(count))
        return rms.isFinite ? rms : 0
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
                let rawL = samples[base]
                let rawR = samples[base + 1]
                let l: Float = rawL.isFinite ? max(-4.0, min(4.0, rawL)) : 0
                let r: Float = rawR.isFinite ? max(-4.0, min(4.0, rawR)) : 0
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
                let raw = samples[f]
                let s: Float = raw.isFinite ? max(-4.0, min(4.0, raw)) : 0
                let pos = idx & mask
                midStorage[pos] = s
                sideStorage[pos] = 0
                sumSq += s * s
                idx += 1
            }
        }
        writeIndex = idx
        os_unfair_lock_unlock(&lock)

        let rms = sqrtf(sumSq / Float(frames))
        return rms.isFinite ? rms : 0
    }

    @discardableResult
    func pushNonInterleavedStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) -> Float {
        guard frames > 0 else { return 0 }
        var sumSq: Float = 0

        os_unfair_lock_lock(&lock)
        var idx = writeIndex
        for f in 0..<frames {
            let rawL = left[f]
            let rawR = right[f]
            let l: Float = rawL.isFinite ? max(-4.0, min(4.0, rawL)) : 0
            let r: Float = rawR.isFinite ? max(-4.0, min(4.0, rawR)) : 0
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

        let rms = sqrtf(sumSq / Float(frames))
        return rms.isFinite ? rms : 0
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

final class CallActivityMonitor: @unchecked Sendable {
    var onCallStateChange: (@Sendable (Bool) -> Void)?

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

final class OutputRouteMonitor: @unchecked Sendable {
    var onHeadphonesStateChange: (@Sendable (Bool) -> Void)?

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

    static func isHeadphonesOrExternal(deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }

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

// MARK: - Event-Driven Intrinsic Incoming Ringtone Monitor (Zero Polling)

final class RingtoneMonitor: @unchecked Sendable {
    var onRingingProcessChange: (@Sendable (AudioObjectID?) -> Void)?

    private static let callBundlePrefixes: [String] = [
        "com.apple.facetime",
        "com.apple.telephonyutilities",
        "com.apple.callservicesd",
        "com.apple.avconferenced",
        "com.apple.communication",
        "us.zoom.xos",
        "com.hnc.discord",
        "com.microsoft.teams",
        "com.tinyspeck.slackmacgap",
        "net.whatsapp.whatsapp",
        "com.cisco.webex",
        "com.skype.skype",
        "ru.keepcoder.telegram"
    ]

    private let queue = DispatchQueue(label: "com.vibepad.ringtonemonitor", qos: .utility)
    private var isMonitoring: Bool = false
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var watchedProcesses: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var lastReportedRingingID: AudioObjectID?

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

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshWatchedProcesses()
        }
        processListListener = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )

        refreshWatchedProcesses()
    }

    private func stopInternal() {
        guard isMonitoring else { return }
        isMonitoring = false

        detachAllProcessListeners()

        if let block = processListListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                queue,
                block
            )
            processListListener = nil
        }

        if lastReportedRingingID != nil {
            lastReportedRingingID = nil
            DispatchQueue.main.async { [weak self] in
                self?.onRingingProcessChange?(nil)
            }
        }
    }

    private func refreshWatchedProcesses() {
        guard isMonitoring else { return }
        detachAllProcessListeners()

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            evaluateRingingState()
            return
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &processIDs) == noErr else {
            evaluateRingingState()
            return
        }

        for pidObj in processIDs where pidObj != kAudioObjectUnknown {
            guard let bundleID = bundleID(for: pidObj)?.lowercased(),
                  Self.isCallProcess(bundleID: bundleID) else { continue }

            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.evaluateRingingState()
            }
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var inAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectAddPropertyListenerBlock(pidObj, &outAddr, queue, block)
            _ = AudioObjectAddPropertyListenerBlock(pidObj, &inAddr, queue, block)
            watchedProcesses[pidObj] = block
        }

        evaluateRingingState()
    }

    private func detachAllProcessListeners() {
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for (pidObj, block) in watchedProcesses {
            _ = AudioObjectRemovePropertyListenerBlock(pidObj, &outAddr, queue, block)
            _ = AudioObjectRemovePropertyListenerBlock(pidObj, &inAddr, queue, block)
        }
        watchedProcesses.removeAll()
    }

    private func evaluateRingingState() {
        guard isMonitoring else { return }

        var activeRinger: AudioObjectID?
        for pidObj in watchedProcesses.keys {
            let outputActive = boolProperty(pidObj, selector: kAudioProcessPropertyIsRunningOutput)
            let inputActive  = boolProperty(pidObj, selector: kAudioProcessPropertyIsRunningInput)
            if outputActive && !inputActive {
                activeRinger = pidObj
                break
            }
        }

        if activeRinger != lastReportedRingingID {
            lastReportedRingingID = activeRinger
            let reported = activeRinger
            DispatchQueue.main.async { [weak self] in
                self?.onRingingProcessChange?(reported)
            }
        }
    }

    private func bundleID(for processObj: AudioObjectID) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(processObj, &addr, 0, nil, &size, &cfStr) == noErr,
              let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    private func boolProperty(_ processObj: AudioObjectID, selector: AudioObjectPropertySelector) -> Bool {
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(processObj, &addr, 0, nil, &size, &val) == noErr else { return false }
        return val != 0
    }

    private static func isCallProcess(bundleID: String) -> Bool {
        callBundlePrefixes.contains { bundleID.hasPrefix($0) }
    }
}

// MARK: - Event-Driven App Focus Monitor (CoreAudio Process Taps, Zero Polling)

enum AppFocusTarget: String, CaseIterable, Identifiable, Sendable {
    case playingNow = "playingNow"
    case appleMusic = "appleMusic"
    case spotify    = "spotify"
    case youtube    = "youtube"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> AppFocusTarget {
        guard let raw else { return .playingNow }
        return AppFocusTarget(rawValue: raw) ?? .playingNow
    }

    var title: String {
        switch self {
        case .playingNow: return "Playing Now"
        case .appleMusic: return "Apple Music"
        case .spotify:    return "Spotify"
        case .youtube:    return "YouTube"
        }
    }

    var shortBadge: String {
        switch self {
        case .playingNow: return "NOW"
        case .appleMusic: return "MUSIC"
        case .spotify:    return "SPOTIFY"
        case .youtube:    return "YOUTUBE"
        }
    }

    var shortDescription: String {
        switch self {
        case .playingNow: return "Locks onto whichever media app is playing"
        case .appleMusic: return "Isolates Apple Music only"
        case .spotify:    return "Isolates Spotify only"
        case .youtube:    return "Isolates YouTube & browser video"
        }
    }
}

struct AppFocusSnapshot: Equatable, Sendable {
    let processIDs: [AudioObjectID]
    let activeAppLabel: String?

    static let empty = AppFocusSnapshot(processIDs: [], activeAppLabel: nil)
}

/// Watches CoreAudio process objects purely via event-driven property listeners (zero polling).
/// Only listens to processes relevant to the selected `AppFocusTarget` and tears down all
/// listeners cleanly when App Focus is off, paused, or sleeping.
final class AppFocusMonitor: @unchecked Sendable {
    var onFocusChange: (@Sendable (AppFocusSnapshot) -> Void)?

    private struct WatchedEntry {
        let objID: AudioObjectID
        let bundleID: String
        let family: String
        let displayLabel: String
        let isYouTubeDedicated: Bool
        let isDedicatedMedia: Bool
    }

    private static let appleMusicPrefixes = [
        "com.apple.music",
        "com.apple.amp.",
        "com.apple.itunes"
    ]

    private static let spotifyPrefixes = [
        "com.spotify."
    ]

    private static let browserPrefixes: [(prefix: String, family: String, label: String)] = [
        ("com.google.chrome",           "com.google.chrome",          "CHROME"),
        ("com.apple.safari",            "com.apple.safari",           "SAFARI"),
        ("com.apple.webkit.gpu",        "com.apple.safari",           "SAFARI"),
        ("com.apple.webkit.webcontent", "com.apple.safari",           "SAFARI"),
        ("company.thebrowser.browser",  "company.thebrowser.browser", "ARC"),
        ("company.thebrowser.dia",      "company.thebrowser.dia",     "DIA"),
        ("com.brave.browser",           "com.brave.browser",          "BRAVE"),
        ("org.mozilla.firefox",         "org.mozilla.firefox",        "FIREFOX"),
        ("com.microsoft.edgemac",       "com.microsoft.edgemac",      "EDGE"),
        ("com.operasoftware.opera",     "com.operasoftware.opera",    "OPERA"),
        ("com.kagi.kagimacos",          "com.kagi.kagimacos",         "ORION"),
        ("app.zen-browser",             "app.zen-browser",            "ZEN"),
        ("com.vivaldi.vivaldi",         "com.vivaldi.vivaldi",        "VIVALDI")
    ]

    private static let dedicatedMediaKeywords = [
        "com.spotify.",
        "com.apple.music",
        "com.apple.tv",
        "com.apple.podcasts",
        "com.apple.quicktimeplayerx",
        "com.tidal.",
        "com.soundcloud.",
        "com.amazon.music",
        "org.videolan.vlc",
        "com.colliderli.iina",
        "tv.plex.",
        "youtube",
        "ytmdesktop",
        "ytmusic"
    ]

    private static let ignoredSystemPrefixes = [
        "com.vibepad",
        "com.apple.mediaremoted",
        "com.apple.audiomxd",
        "com.apple.controlcenter",
        "com.apple.assistantd",
        "com.apple.corespeech",
        "com.apple.siri",
        "com.apple.universalaccessd",
        "com.apple.accessibility",
        "com.apple.voicebankingd",
        "com.apple.heard",
        "com.apple.cmio.",
        "com.apple.cloudpaird",
        "com.apple.notificationcenterui",
        "com.apple.systemsoundserver",
        "com.apple.soundanalysisd",
        "com.apple.loginwindow",
        "com.apple.windowserver",
        "com.apple.dock",
        "com.apple.finder",
        "com.apple.telephonyutilities",
        "com.apple.callservicesd",
        "com.apple.avconferenced",
        "com.apple.mobilephone",
        "com.apple.facetime",
        "com.apple.communication",
        "theboringteam.boringnotch"
    ]

    private let queue = DispatchQueue(label: "com.vibepad.appfocus", qos: .utility)
    private var isMonitoring: Bool = false
    private var target: AppFocusTarget = .playingNow
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var watchedListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var watchedEntries: [WatchedEntry] = []
    private var activeSinceByFamily: [String: CFTimeInterval] = [:]
    private var lockedFamily: String?
    private var lastPublished: AppFocusSnapshot = .empty
    private var pendingDropWork: DispatchWorkItem?

    deinit {
        stop()
    }

    func start(target: AppFocusTarget) {
        queue.async { [weak self] in
            guard let self else { return }
            self.target = target
            if self.isMonitoring {
                self.lockedFamily = nil
                self.activeSinceByFamily.removeAll()
                self.refreshWatchedProcesses(immediateDrop: true)
            } else {
                self.startInternal()
            }
        }
    }

    func setTarget(_ newTarget: AppFocusTarget) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.target != newTarget else { return }
            self.target = newTarget
            self.lockedFamily = nil
            self.activeSinceByFamily.removeAll()
            if self.isMonitoring {
                self.refreshWatchedProcesses(immediateDrop: true)
            }
        }
    }

    func stop() {
        queue.sync { [weak self] in
            self?.stopInternal()
        }
    }

    /// Synchronous snapshot helper used for automated CoreAudio process verification.
    func inspectCurrentTarget(_ inspectTarget: AppFocusTarget) -> (matchedCount: Int, activeSnapshot: AppFocusSnapshot) {
        queue.sync {
            let entries = Self.enumerateMatchingEntries(for: inspectTarget)
            var activeFamilies = Set<String>()
            for e in entries where Self.isOutputRunning(e.objID) {
                activeFamilies.insert(e.family)
            }
            let snap = Self.selectSnapshot(
                target: inspectTarget,
                entries: entries,
                activeFamilies: activeFamilies,
                lockedFamily: nil,
                activeSince: [:]
            ).snapshot
            return (entries.count, snap)
        }
    }

    private func startInternal() {
        guard !isMonitoring else { return }
        isMonitoring = true
        lockedFamily = nil
        activeSinceByFamily.removeAll()

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshWatchedProcesses(immediateDrop: false)
        }
        processListListener = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )

        refreshWatchedProcesses(immediateDrop: true)
    }

    private func stopInternal() {
        pendingDropWork?.cancel()
        pendingDropWork = nil

        guard isMonitoring else { return }
        isMonitoring = false

        detachAllProcessListeners()
        watchedEntries.removeAll()
        activeSinceByFamily.removeAll()
        lockedFamily = nil

        if let block = processListListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                queue,
                block
            )
            processListListener = nil
        }

        if lastPublished != .empty {
            lastPublished = .empty
            DispatchQueue.main.async { [weak self] in
                self?.onFocusChange?(.empty)
            }
        }
    }

    private func refreshWatchedProcesses(immediateDrop: Bool) {
        guard isMonitoring else { return }
        detachAllProcessListeners()

        let entries = Self.enumerateMatchingEntries(for: target)
        watchedEntries = entries

        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for entry in entries {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.evaluateActiveFocus(immediateDrop: false)
            }
            _ = AudioObjectAddPropertyListenerBlock(entry.objID, &outAddr, queue, block)
            watchedListeners[entry.objID] = block
        }

        evaluateActiveFocus(immediateDrop: immediateDrop)
    }

    private func detachAllProcessListeners() {
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for (pidObj, block) in watchedListeners {
            _ = AudioObjectRemovePropertyListenerBlock(pidObj, &outAddr, queue, block)
        }
        watchedListeners.removeAll()
    }

    private func evaluateActiveFocus(immediateDrop: Bool) {
        guard isMonitoring else { return }

        let now = CACurrentMediaTime()
        var activeFamilies = Set<String>()
        for entry in watchedEntries {
            if Self.isOutputRunning(entry.objID) {
                activeFamilies.insert(entry.family)
            }
        }

        for fam in activeFamilies where activeSinceByFamily[fam] == nil {
            activeSinceByFamily[fam] = now
        }
        activeSinceByFamily = activeSinceByFamily.filter { activeFamilies.contains($0.key) }

        let selection = Self.selectSnapshot(
            target: target,
            entries: watchedEntries,
            activeFamilies: activeFamilies,
            lockedFamily: lockedFamily,
            activeSince: activeSinceByFamily
        )
        lockedFamily = selection.winningFamily
        let snap = selection.snapshot

        if !snap.processIDs.isEmpty {
            // Instant wakeup on play or app switch (zero latency)
            pendingDropWork?.cancel()
            pendingDropWork = nil
            publishIfChanged(snap)
        } else if immediateDrop || lastPublished.processIDs.isEmpty {
            pendingDropWork?.cancel()
            pendingDropWork = nil
            publishIfChanged(.empty)
        } else {
            // Debounce brief track-skip pauses (1.8 s) before tearing down the tap for 0% idle CPU
            guard pendingDropWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isMonitoring else { return }
                self.pendingDropWork = nil
                self.lockedFamily = nil
                self.publishIfChanged(.empty)
            }
            pendingDropWork = work
            queue.asyncAfter(deadline: .now() + 1.8, execute: work)
        }
    }

    private func publishIfChanged(_ snapshot: AppFocusSnapshot) {
        guard snapshot != lastPublished else { return }
        lastPublished = snapshot
        let out = snapshot
        DispatchQueue.main.async { [weak self] in
            self?.onFocusChange?(out)
        }
    }

    private static func selectSnapshot(
        target: AppFocusTarget,
        entries: [WatchedEntry],
        activeFamilies: Set<String>,
        lockedFamily: String?,
        activeSince: [String: CFTimeInterval]
    ) -> (snapshot: AppFocusSnapshot, winningFamily: String?) {
        guard !entries.isEmpty, !activeFamilies.isEmpty else {
            return (.empty, nil)
        }

        switch target {
        case .appleMusic, .spotify:
            let ids = entries.map(\.objID).sorted()
            return (AppFocusSnapshot(processIDs: ids, activeAppLabel: target.shortBadge), entries.first?.family)

        case .youtube:
            // Tier 1: Dedicated YouTube / YouTube Music app or PWA currently playing
            let dedicatedActive = entries.filter { $0.isYouTubeDedicated && activeFamilies.contains($0.family) }
            if let fam = dedicatedActive.first?.family {
                let ids = entries.filter { $0.family == fam }.map(\.objID).sorted()
                return (AppFocusSnapshot(processIDs: ids, activeAppLabel: "YOUTUBE"), fam)
            }
            // Tier 2: Active browser playing YouTube (keep locked browser if still playing, else newest active)
            let chosenFam: String
            if let locked = lockedFamily, activeFamilies.contains(locked) {
                chosenFam = locked
            } else {
                chosenFam = activeFamilies.max { (activeSince[$0] ?? 0) < (activeSince[$1] ?? 0) } ?? activeFamilies.first!
            }
            let famEntries = entries.filter { $0.family == chosenFam }
            let ids = famEntries.map(\.objID).sorted()
            return (AppFocusSnapshot(processIDs: ids, activeAppLabel: "YOUTUBE"), chosenFam)

        case .playingNow:
            // Stay locked on the currently playing app until it stops; otherwise prefer dedicated media / newest active
            let chosenFam: String
            if let locked = lockedFamily, activeFamilies.contains(locked) {
                chosenFam = locked
            } else {
                chosenFam = activeFamilies.max { lhs, rhs in
                    let lhsMedia = entries.contains { $0.family == lhs && $0.isDedicatedMedia }
                    let rhsMedia = entries.contains { $0.family == rhs && $0.isDedicatedMedia }
                    if lhsMedia != rhsMedia { return !lhsMedia && rhsMedia }
                    return (activeSince[lhs] ?? 0) < (activeSince[rhs] ?? 0)
                } ?? activeFamilies.first!
            }
            let famEntries = entries.filter { $0.family == chosenFam }
            let ids = famEntries.map(\.objID).sorted()
            let label = famEntries.first?.displayLabel ?? "MEDIA"
            return (AppFocusSnapshot(processIDs: ids, activeAppLabel: label), chosenFam)
        }
    }

    private static func enumerateMatchingEntries(for target: AppFocusTarget) -> [WatchedEntry] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &processIDs) == noErr else {
            return []
        }

        var results: [WatchedEntry] = []
        results.reserveCapacity(12)

        for objID in processIDs where objID != kAudioObjectUnknown {
            guard let rawBundle = bundleID(for: objID), !rawBundle.isEmpty else { continue }
            let bid = rawBundle.lowercased()
            if isIgnoredSystemProcess(bid) { continue }

            let pid = processPID(for: objID)
            let appName = pid > 0 ? (NSRunningApplication(processIdentifier: pid)?.localizedName ?? "") : ""
            let lowerName = appName.lowercased()

            switch target {
            case .appleMusic:
                guard appleMusicPrefixes.contains(where: { bid.hasPrefix($0) }) else { continue }
                results.append(WatchedEntry(
                    objID: objID, bundleID: bid, family: "com.apple.music",
                    displayLabel: "MUSIC", isYouTubeDedicated: false, isDedicatedMedia: true
                ))

            case .spotify:
                guard spotifyPrefixes.contains(where: { bid.hasPrefix($0) }) else { continue }
                results.append(WatchedEntry(
                    objID: objID, bundleID: bid, family: "com.spotify.client",
                    displayLabel: "SPOTIFY", isYouTubeDedicated: false, isDedicatedMedia: true
                ))

            case .youtube:
                let isDedicatedYT = bid.contains("youtube") || bid.contains("ytmdesktop") || bid.contains("ytmusic") || lowerName.contains("youtube")
                if isDedicatedYT {
                    results.append(WatchedEntry(
                        objID: objID, bundleID: bid, family: "youtube:\(bid)",
                        displayLabel: "YOUTUBE", isYouTubeDedicated: true, isDedicatedMedia: true
                    ))
                } else if let browser = browserFamily(for: bid) {
                    results.append(WatchedEntry(
                        objID: objID, bundleID: bid, family: browser.family,
                        displayLabel: browser.label, isYouTubeDedicated: false, isDedicatedMedia: false
                    ))
                }

            case .playingNow:
                let family: String
                let label: String
                if appleMusicPrefixes.contains(where: { bid.hasPrefix($0) }) {
                    family = "com.apple.music"; label = "MUSIC"
                } else if spotifyPrefixes.contains(where: { bid.hasPrefix($0) }) {
                    family = "com.spotify.client"; label = "SPOTIFY"
                } else if bid.contains("youtube") || bid.contains("ytmdesktop") || bid.contains("ytmusic") || lowerName.contains("youtube") {
                    family = "youtube:\(bid)"; label = "YOUTUBE"
                } else if let browser = browserFamily(for: bid) {
                    family = browser.family; label = browser.label
                } else {
                    family = canonicalFamily(for: bid)
                    label = cleanShortLabel(appName: appName, bundleID: bid)
                }
                let isMedia = dedicatedMediaKeywords.contains(where: { bid.contains($0) }) || lowerName.contains("youtube") || lowerName.contains("music")
                results.append(WatchedEntry(
                    objID: objID, bundleID: bid, family: family,
                    displayLabel: label, isYouTubeDedicated: false, isDedicatedMedia: isMedia
                ))
            }
        }
        return results
    }

    private static func browserFamily(for bid: String) -> (family: String, label: String)? {
        for item in browserPrefixes where bid.hasPrefix(item.prefix) {
            return (item.family, item.label)
        }
        return nil
    }

    private static func canonicalFamily(for bid: String) -> String {
        let parts = bid.split(separator: ".")
        if parts.count >= 3 {
            return parts.prefix(3).joined(separator: ".")
        }
        return bid
    }

    private static func cleanShortLabel(appName: String, bundleID: String) -> String {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return String(trimmed.uppercased().prefix(10))
        }
        let last = bundleID.split(separator: ".").last.map(String.init) ?? "MEDIA"
        return String(last.uppercased().prefix(10))
    }

    private static func isIgnoredSystemProcess(_ bid: String) -> Bool {
        ignoredSystemPrefixes.contains { bid.hasPrefix($0) }
    }

    private static func bundleID(for processObj: AudioObjectID) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(processObj, &addr, 0, nil, &size, &cfStr) == noErr,
              let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    private static func processPID(for processObj: AudioObjectID) -> pid_t {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(processObj, &addr, 0, nil, &size, &pid) == noErr else { return 0 }
        return pid
    }

    private static func isOutputRunning(_ processObj: AudioObjectID) -> Bool {
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(processObj, &addr, 0, nil, &size, &val) == noErr else { return false }
        return val != 0
    }
}

// MARK: - System Audio Analyzer & Peak Vocal Articulation DSP

final class AudioAnalyzer: @unchecked Sendable {

    private static let zeroSpectrum: [Float] = Array(repeating: 0, count: 21)

    // Callbacks
    var onTactileFrame: (@Sendable (TactileFrame) -> Void)?
    var onStateChange: (@Sendable (CaptureState) -> Void)?

    // Core Audio Tap & Aggregate Device handles (System Audio mode)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48_000.0
    private var usesFallbackOutputSubdevice: Bool = false
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var currentTargetProcessIDs: [AudioObjectID]?
    private var currentTapLabel: String = "VibePAD System Audio Tap"

    // Live Mic Core Audio Input handles (Live Mic mode — zero AVAudioEngine overhead)
    private var liveMicMode: Bool = false
    private var micDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var micIOProcID: AudioDeviceIOProcID?
    private var defaultInputListenerBlock: AudioObjectPropertyListenerBlock?
    private var micCalibrationEndTime: CFTimeInterval = 0
    private var micCalibrationSumRMS: Float = 0
    private var micCalibrationCount: Int = 0
    private var micNoiseFloorRMS: Float = 0.0012
    private var micSmoothRMS: Float = 0.002
    private var prevMicBroadband: Float = 0
    private var lastClapOnsetTime: CFTimeInterval = 0
    private var pendingMicClapStrength: Float = 0

    // Dual-resolution FFT geometry (zero allocations per tick):
    // - 2048-pt (42.6 ms, 23.4 Hz/bin): ultra-sharp sub-bass & fine HPS/Harmonic-Comb vocal pitch
    // - 1024-pt (21.3 ms, 46.9 Hz/bin): razor-sharp phoneme window matching nospeaker's 25 ms speech frames
    // - 256-pt inverse FFT (0..6 kHz -> 12 kHz fs) + Order-14 LPC evaluated on 512-pt (23.4 Hz/bin) curve
    private let fftSize = 2048
    private let log2N: vDSP_Length = 11
    private let vocalFFTSize = 1024
    private let log2VocalN: vDSP_Length = 10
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
    private var vocalModeEnabled: Bool = false
    private var cinemaModeEnabled: Bool = false
    private var ringtoneModeEnabled: Bool = false
    private var spectrumEnabled: Bool = false
    private var visualMode: DSPVisualMode = .bass
    private var lastNonSilentTime: CFTimeInterval = 0
    private var latestInputRMS: Float = 0
    private let silenceThresholdRMS: Float = 0.0012 // ~ -58 dBFS
    private let wakeThresholdRMS: Float = 0.0016
    private let silenceSleepDelay: CFTimeInterval = 2.5

    // Preallocated vDSP FFT & Hybrid Harmonic-Comb / LPC buffers (zero allocations in hot path)
    private var fftSetup2048: FFTSetup?
    private var fftSetup1024: FFTSetup?
    private var fftSetup512: FFTSetup?
    private var fftSetup256: FFTSetup?

    private var hann2048: [Float]
    private var hann1024: [Float]
    private var timeBuffer: [Float]
    private var sideTimeBuffer: [Float]
    private var windowed2048: [Float]
    private var windowed1024: [Float]
    private var real2048: [Float]
    private var imag2048: [Float]
    private var magnitudes: [Float]
    private var sideMagnitudes: [Float]

    // 1024-pt (21.3 ms) sharp phoneme Mid/Side buffers
    private var real1024: [Float]
    private var imag1024: [Float]
    private var vocalMidMag1024: [Float]
    private var vocalSideMag1024: [Float]
    private var centerVocalFine: [Float]      // 256 bins at 23.4 Hz spacing (0..6 kHz)
    private var centerVocalPhoneme: [Float]   // 128 bins at 46.9 Hz spacing (0..6 kHz, 21.3 ms sharp!)

    // 512-pt Aliasing-Free Boersma Pitch ACF + 256-pt Phoneme LPC + Harmonic-Comb Fusion buffers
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
    private var lpcEnvelope: [Float]          // 256 bins (0..6 kHz at 23.4 Hz)
    private var harmonicEnvelope: [Float]     // 256 bins (pre-emphasized k*f0 harmonic comb)
    private var fusedFormantEnvelope: [Float] // 256 bins (Harmonic-Comb + LPC fusion!)
    private var peakFreqs: [Double]           // Fixed-capacity ordered peak scratch (16)
    private var peakAmps: [Float]
    private var peakSharps: [Float]

    // Zero-lag 3-frame median filters (reset cleanly on fresh voiced syllable onsets)
    private var medF0 = Median3(165.0)
    private var medF1 = Median3(500.0)
    private var medF2 = Median3(1550.0)
    private var medF3 = Median3(2650.0)
    private var wasVoicedPrev: Bool = false

    // Adaptive AGC & onset detection state (touched only on dspQueue)
    private var agcPeak: Float = 0.04
    private var vocalAgcPeak: Float = 0.018
    private var cinemaAgcPeak: Float = 0.055
    private var ringtoneAgcPeak: Float = 0.025
    private var subAvg: Float = 0.001
    private var kickAvg: Float = 0.001
    private var rhythmAvg: Float = 0.001
    private var vocalAvg: Float = 0.001
    private var cinemaImpactAvg: Float = 0.002
    private var ringtoneAvg: Float = 0.001
    private var prevKickVal: Float = 0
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
    private var smoothCentroidHz: Double = 78.0
    private var trackedF0: Double = 165.0
    private var trackedF1: Double = 500.0
    private var trackedF2: Double = 1550.0
    private var trackedF3: Double = 2650.0
    private var smoothRingtoneCentroid: Float = 0.5
    private var visualBars: [Float] = Array(repeating: 0, count: 21)

    // V4 Drop-Bloom (~2.5 s rolling contrast) & Mid-Harmony state (touched only on dspQueue)
    private var midAgcPeak: Float = 0.025
    private var shortDropEnergy: Float = 0.0
    private var longDropBaseline: Float = 0.25
    private var dropBloomValue: Float = 0.0
    private var dropWarmupFrames: Int = 0
    private var lastDropBloomTime: CFTimeInterval = 0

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
        self.timeBuffer           = [Float](repeating: 0, count: fftSize)
        self.sideTimeBuffer       = [Float](repeating: 0, count: fftSize)
        self.windowed2048         = [Float](repeating: 0, count: fftSize)
        self.windowed1024         = [Float](repeating: 0, count: vocalFFTSize)
        self.real2048             = [Float](repeating: 0, count: half2048)
        self.imag2048             = [Float](repeating: 0, count: half2048)
        self.magnitudes           = [Float](repeating: 0, count: half2048)
        self.sideMagnitudes       = [Float](repeating: 0, count: half2048)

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
    }

    deinit {
        stop()
        if let s = fftSetup2048 { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup1024 { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup512  { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup256  { vDSP_destroy_fftsetup(s) }
    }

    // MARK: - Configuration & Lifecycle

    func configure(vocalEnabled: Bool, cinemaEnabled: Bool = false, ringtoneMode: Bool = false, visualMode: DSPVisualMode) {
        os_unfair_lock_lock(&stateLock)
        self.vocalModeEnabled = vocalEnabled
        self.cinemaModeEnabled = cinemaEnabled
        self.ringtoneModeEnabled = ringtoneMode
        self.visualMode = visualMode
        os_unfair_lock_unlock(&stateLock)
    }

    /// Enables 21-bar spectrum computation ONLY while the menu popover is visible (saves CPU & allocations).
    func setSpectrumEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&stateLock)
        self.spectrumEnabled = enabled
        os_unfair_lock_unlock(&stateLock)
    }

    /// Lightweight first-launch permission probe: triggers macOS's "System Audio Recording Only" prompt
    /// (if not yet decided) and immediately releases the probe tap without keeping any audio device open.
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
        let idsCopy = targetProcessIDs
        dspQueue.async { [weak self] in
            self?.startInternal(targetProcessIDs: idsCopy, tapLabel: tapLabel)
        }
    }

    /// Starts real-time CoreAudio Live Mic input with automatic 0.5 s room noise-floor calibration
    /// and Clap / Tap-Beat trigger detection. Automatically requests macOS microphone permission if needed.
    func startLiveMic() {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        switch auth {
        case .authorized:
            dspQueue.async { [weak self] in
                self?.startLiveMicInternal()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.dspQueue.async {
                        self.startLiveMicInternal()
                    }
                } else {
                    self.emitState(.error("Microphone permission required for Live Mic. Enable VibePAD in System Settings → Privacy & Security → Microphone."))
                }
            }
        case .denied, .restricted:
            emitState(.error("Microphone permission required for Live Mic. Enable VibePAD in System Settings → Privacy & Security → Microphone."))
        @unknown default:
            emitState(.error("Microphone access unavailable on this Mac."))
        }
    }

    func stop() {
        dspQueue.sync { [weak self] in
            self?.stopInternal(notifyStopped: true)
        }
    }

    private func startInternal(targetProcessIDs: [AudioObjectID]?, tapLabel: String) {
        stopInternal(notifyStopped: false)
        liveMicMode = false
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
            micCalibrationEndTime = now + 0.50
            micCalibrationSumRMS = 0
            micCalibrationCount = 0
            micNoiseFloorRMS = silenceThresholdRMS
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

    // MARK: - Core Audio Live Mic Input Setup (Auto-Rebinds on AirPods / Mic Switch)

    private func setupCoreAudioLiveMic() throws {
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        guard status == noErr, devID != kAudioObjectUnknown else {
            throw NSError(
                domain: "VibePAD.Audio",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "No microphone input device detected."]
            )
        }

        // Read hardware sample rate safely
        var inputASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var asbdAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(devID, &asbdAddr, 0, nil, &asbdSize, &inputASBD) == noErr,
           inputASBD.mSampleRate > 8000 {
            self.sampleRate = inputASBD.mSampleRate
        } else {
            var nomSR: Float64 = 48_000.0
            var srSize = UInt32(MemoryLayout<Float64>.size)
            var srAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(devID, &srAddr, 0, nil, &srSize, &nomSR) == noErr, nomSR > 8000 {
                self.sampleRate = nomSR
            } else {
                self.sampleRate = 48_000.0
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

    // MARK: - Core Audio Process Tap Setup (Stereo Global, App Focus Mixdown, or Ringtone Tap)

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
        let isMic = liveMicMode

        if isMic {
            if now < micCalibrationEndTime {
                // 0.50 s automatic room noise-floor calibration (ignores fan / AC drone)
                micCalibrationSumRMS += blockRMS
                micCalibrationCount += 1
                let avgFloor = micCalibrationSumRMS / Float(max(1, micCalibrationCount))
                micNoiseFloorRMS = max(silenceThresholdRMS, min(0.08, avgFloor))
                micSmoothRMS = micNoiseFloorRMS
                lastNonSilentTime = now
            } else {
                let effectiveSilence = max(silenceThresholdRMS, micNoiseFloorRMS * 1.45)
                let effectiveWake = max(wakeThresholdRMS, micNoiseFloorRMS * 1.70)

                // Fast RMS transient detector for sharp Claps / Snaps / Desk Taps
                let clapBaseline = max(micNoiseFloorRMS * 3.8, micSmoothRMS * 2.45)
                if blockRMS > max(0.022, clapBaseline) && (now - lastClapOnsetTime) > 0.14 {
                    let ratio = blockRMS / max(0.008, clapBaseline)
                    let strength = min(1.0, max(0.35, (ratio - 0.85) * 0.65))
                    pendingMicClapStrength = max(pendingMicClapStrength, strength)
                }

                // Slow tracking smooth RMS (follows steady room ambience without swallowing claps)
                let smoothAlpha: Float = blockRMS > micSmoothRMS ? 0.12 : 0.04
                micSmoothRMS += (blockRMS - micSmoothRMS) * smoothAlpha

                if isSleeping {
                    if blockRMS >= effectiveWake {
                        lastNonSilentTime = now
                        isSleeping = false
                        shouldWake = true
                    }
                } else if blockRMS >= effectiveSilence {
                    lastNonSilentTime = now
                }
            }
        } else {
            if isSleeping {
                if blockRMS >= wakeThresholdRMS {
                    lastNonSilentTime = now
                    isSleeping = false
                    shouldWake = true
                }
            } else if blockRMS >= silenceThresholdRMS {
                lastNonSilentTime = now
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

    // MARK: - DSP Analysis Loop (100 Hz / 10 ms Hop When Active, 0 Hz When Auto-Sleeping)

    private func startTickTimer() {
        stopTickTimer()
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

    private func resetDSPState() {
        agcPeak = 0.04
        vocalAgcPeak = 0.018
        cinemaAgcPeak = 0.055
        ringtoneAgcPeak = 0.025
        subAvg = 0.001
        kickAvg = 0.001
        rhythmAvg = 0.001
        vocalAvg = 0.001
        cinemaImpactAvg = 0.002
        ringtoneAvg = 0.001
        prevKickVal = 0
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
        smoothCentroidHz = 78.0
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
        longDropBaseline = 0.25
        dropBloomValue = 0.0
        dropWarmupFrames = 0
        lastDropBloomTime = 0
        prevMicBroadband = 0
        lastClapOnsetTime = 0
        for i in 0..<visualBars.count { visualBars[i] = 0 }
    }

    // MARK: - Zero-Allocation vDSP FFT Helpers

    private func computeMagnitudes2048(source: [Float], into dest: inout [Float]) {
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
                vDSP_zvmags(&split, 1, &dest, 1, vDSP_Length(halfN))
            }
        }
        var invScale = Float(1.0 / Double(fftSize * fftSize))
        vDSP_vsmul(dest, 1, &invScale, &dest, 1, vDSP_Length(halfN))
        var count32 = Int32(halfN)
        vvsqrtf(&dest, dest, &count32)
    }

    /// Crisp 1024-sample (21.3 ms) Hann-windowed FFT on the most recent half of `source`
    /// for razor-sharp phoneme boundaries and diphthong transitions (zero allocations).
    private func computeLatestMagnitudes1024(source2048: [Float], into dest: inout [Float]) {
        guard let fftSetup1024 else { return }
        let halfN = vocalFFTSize / 2
        let offset = fftSize - vocalFFTSize // Latest 21.3 ms of audio!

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

    /// 512-pt Wiener-Khinchin inverse FFT (effective fs = 12 kHz, 42.67 ms window)
    /// Gives aliasing-free Boersma pitch autocorrelation down to 85 Hz (lag 141 << 512).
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

    /// 256-pt Wiener-Khinchin inverse FFT (effective fs = 12 kHz) converting real even power `acfReal256[0..<128]` into `dest[0..<256]`.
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

    /// Closed-form normalized autocorrelation of a Hann window at fractional lag `u = lag / N` (Praat Boersma 1993).
    private static func hannWindowACF(_ u: Double) -> Double {
        let clamped = max(0.0, min(0.99, u))
        let oneMinus = 1.0 - clamped
        let twoPiU = 2.0 * .pi * clamped
        return oneMinus * (2.0 / 3.0 + (1.0 / 3.0) * cos(twoPiU)) + sin(twoPiU) / (2.0 * .pi)
    }

    /// Fallback box peak picker with parabolic sub-bin interpolation.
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

    /// Zero-allocation ordered vocal-tract formant extractor (`F1 < F2 < F3`):
    /// Finds genuine local spectral resonances in `fusedFormantEnvelope` and assigns them in
    /// ascending linguistic order, preventing `f0` lock-on or `F3` stealing `F2` on back vowels (`/u/`, `/o/`).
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

        // Collect up to 16 local maxima in ascending frequency order (zero heap allocations)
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

        // 1. Assign F1 (`f1Floor`–950 Hz): if two clear peaks sit in [f1Floor, 950] separated by >= 220 Hz,
        //    prefer the lower peak as F1 (classic /u/ "oo" & /o/ "oh" separation) while rejecting f0!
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
            f1Hz = fb.hz
            f1Amp = fb.amp
        }

        // 2. Assign F2 (max(F1 + 210, 620)..2,750 Hz), keeping F3 (> 2,300 Hz) from stealing F2 on back vowels!
        let f2Lo = max(f1Hz + 210.0, 620.0)
        var f2Idx = -1
        var f2BestScore: Float = -1
        for i in 0..<peakCount {
            let f = peakFreqs[i]
            guard f >= f2Lo && f <= 2750.0 else { continue }
            let octDist = abs(log2(f / max(620.0, trackedF2)))
            let continuity = Float(1.0 / (1.0 + octDist * 0.24))
            // Mild preference for canonical vocal F2 core (< 2,350 Hz) when competing with F3
            let f2ZoneBias: Float = f <= 2350.0 ? 1.12 : 0.88
            let score = peakAmps[i] * continuity * f2ZoneBias * min(1.75, peakSharps[i] * 0.80)
            if score > f2BestScore {
                f2BestScore = score
                f2Idx = i
            }
        }
        // If winning F2 landed in upper F3 territory (> 2,350 Hz), check if a clear genuine F2 sits below it!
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
            f2Hz = fb.hz
            f2Amp = fb.amp
        }

        // 3. Assign F3 (max(F2 + 320, 1,750)..3,950 Hz)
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
            f3Hz = peakFreqs[f3Idx]
            f3Amp = peakAmps[f3Idx]
            f3Sharp = peakSharps[f3Idx] > 1.18
        } else {
            let fb = pickFormantPeak(in: Int(floor(f3Lo / binHz))..<Int(ceil(3950.0 / binHz)), binHz: binHz, previousHz: trackedF3)
            f3Hz = fb.hz
            f3Amp = fb.amp
            f3Sharp = fb.sharpness > 1.24
        }

        return (f1Hz, f1Amp, f2Hz, f2Amp, f3Hz, f3Amp, f3Sharp)
    }

    /// Direct offline/hardware verification entry point running the exact production DSP path.
    func analyzeOfflineFrame(
        mid2048: [Float],
        side2048: [Float],
        sampleRate sr: Double,
        now: CFTimeInterval,
        vocalMode: Bool,
        cinemaMode: Bool = false,
        liveMic: Bool = false,
        pendingClap: Float = 0
    ) -> TactileFrame {
        guard mid2048.count >= fftSize, side2048.count >= fftSize else {
            return TactileFrame(isLiveMic: liveMic, isSilent: true)
        }
        self.sampleRate = sr
        var rmsSq: Float = 0
        let latestStart = fftSize - 512
        for i in 0..<fftSize {
            let rawM = mid2048[i]
            let rawS = side2048[i]
            let m: Float = rawM.isFinite ? max(-4.0, min(4.0, rawM)) : 0
            let s: Float = rawS.isFinite ? max(-4.0, min(4.0, rawS)) : 0
            timeBuffer[i] = m
            sideTimeBuffer[i] = s
            if i >= latestStart { rmsSq += m * m }
        }
        let rms = sqrtf(rmsSq / 512.0)
        if !rms.isFinite || rms < silenceThresholdRMS * 0.65 {
            wasVoicedPrev = false
            return TactileFrame(isLiveMic: liveMic, isSilent: true)
        }
        let visMode: DSPVisualMode = cinemaMode ? .cinema : (vocalMode ? .lyrics : .bass)
        return computeTactileFrame(
            now: now,
            runVocalDSP: vocalMode,
            runCinemaDSP: cinemaMode,
            runRingtoneDSP: false,
            isLiveMic: liveMic,
            pendingClap: pendingClap,
            currentVisual: visMode,
            computeSpectrum: false
        )
    }

    private func analyzeTick() {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&stateLock)
        let running = isRunning
        let isMic = liveMicMode
        let calibrating = isMic && (now < micCalibrationEndTime)
        let floorRMS = isMic ? max(silenceThresholdRMS, micNoiseFloorRMS * 1.45) : silenceThresholdRMS
        let silentDuration = now - lastNonSilentTime
        let currentRMS = latestInputRMS
        let runVocalDSP = vocalModeEnabled
        let runCinemaDSP = cinemaModeEnabled
        let runRingtoneDSP = ringtoneModeEnabled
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
            onTactileFrame?(TactileFrame(isLiveMic: isMic, spectrum: Self.zeroSpectrum, isSilent: true))
            emitState(.sleeping)
            return
        }
        os_unfair_lock_unlock(&stateLock)
        guard running else { return }

        if calibrating {
            onTactileFrame?(TactileFrame(isLiveMic: true, isCalibratingMic: true, spectrum: Self.zeroSpectrum, isSilent: true))
            return
        }

        if currentRMS < floorRMS * 0.65 && silentDuration > 0.35 && latchedClap <= 0.05 {
            wasVoicedPrev = false
            var quiet = TactileFrame(isLiveMic: isMic, spectrum: Self.zeroSpectrum, isSilent: true)
            if wantSpectrum {
                for i in 0..<visualBars.count { visualBars[i] *= 0.78 }
                quiet.spectrum = visualBars
            }
            onTactileFrame?(quiet)
            return
        }

        // 1. Copy latest 2048 Mid samples (plus Side samples when Vocal or Cinema Mid/Side analysis is active)
        ringBuffer.copyLatest(count: fftSize, midDest: &timeBuffer, sideDest: &sideTimeBuffer, includeSide: runVocalDSP || runCinemaDSP)
        let frame = computeTactileFrame(
            now: now,
            runVocalDSP: runVocalDSP,
            runCinemaDSP: runCinemaDSP,
            runRingtoneDSP: runRingtoneDSP,
            isLiveMic: isMic,
            pendingClap: latchedClap,
            currentVisual: currentVisual,
            computeSpectrum: wantSpectrum
        )
        onTactileFrame?(frame)
    }

    private func computeTactileFrame(
        now: CFTimeInterval,
        runVocalDSP: Bool,
        runCinemaDSP: Bool,
        runRingtoneDSP: Bool,
        isLiveMic: Bool,
        pendingClap: Float,
        currentVisual: DSPVisualMode,
        computeSpectrum: Bool
    ) -> TactileFrame {
        computeMagnitudes2048(source: timeBuffer, into: &magnitudes)

        let halfN = fftSize / 2
        let binHz = sampleRate / Double(fftSize) // ~23.4375 Hz at 48 kHz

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

        // 2. Fast-path Intrinsic Ringtone DSP when an incoming call is ringing
        if runRingtoneDSP {
            let ringRange = binRange(250, 3600)
            let rawRing = bandRMS(magnitudes, ringRange) * 1.85
            if rawRing > ringtoneAgcPeak {
                ringtoneAgcPeak += (rawRing - ringtoneAgcPeak) * 0.16
            } else {
                ringtoneAgcPeak = max(0.015, ringtoneAgcPeak * 0.992)
            }
            let ringNorm = min(1.0, rawRing / max(ringtoneAgcPeak, 0.015))
            ringtoneAvg = ringtoneAvg * 0.86 + ringNorm * 0.14
            let ringDelta = max(0, ringNorm - prevRingtoneVal)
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
                let w = Double(magnitudes[b] * magnitudes[b])
                cNum += w * (Double(b) * binHz)
                cDen += w
            }
            if cDen > 1e-10 {
                let hz = max(250.0, min(3200.0, cNum / cDen))
                let norm = Float((log2(hz) - log2(250.0)) / (log2(3200.0) - log2(250.0)))
                smoothRingtoneCentroid += (norm - smoothRingtoneCentroid) * 0.30
            }

            if computeSpectrum {
                let halfBars = visualBars.count / 2
                for offset in 0...halfBars {
                    let frac = Float(offset) / Float(halfBars)
                    let lo = 250.0 * pow(13.0, Double(frac))
                    let hi = 250.0 * pow(13.0, Double(min(1.0, frac + 0.14)))
                    let bar = min(1.0, powf(bandRMS(magnitudes, binRange(lo, hi)) / max(ringtoneAgcPeak, 0.015) * 1.4, 0.85))
                    let target = max(bar, offset <= 3 ? ringOnset * (1.0 - frac * 1.2) : 0)
                    let cur = visualBars[halfBars + offset]
                    let nextVal = cur + (target - cur) * (target > cur ? 0.58 : 0.24)
                    visualBars[halfBars + offset] = nextVal
                    visualBars[halfBars - offset] = nextVal
                }
            }

            var frame = TactileFrame(spectrum: computeSpectrum ? visualBars : Self.zeroSpectrum, isSilent: false)
            frame.ringtoneEnergy = vibeSanitizeFloat(ringNorm, min: 0, max: 1)
            frame.ringtoneCentroidNorm = vibeSanitizeFloat(smoothRingtoneCentroid, min: 0, max: 1, fallback: 0.5)
            frame.ringtoneOnset = vibeSanitizeFloat(ringOnset, min: 0, max: 1)
            return frame
        }

        // 3. Low-end, rhythmic, mid-harmony, Drop-Bloom & Live Mic Clap bands (Single-Pass Mid channel)
        let subRange    = binRange(28, 86)
        let kickRange   = binRange(86, 175)
        let rhythmRange = binRange(175, 420)
        let midRange    = binRange(240, 2200)

        let rawSub    = bandRMS(magnitudes, subRange) * 2.15
        let rawKick   = bandRMS(magnitudes, kickRange) * 2.00
        let rawRhythm = bandRMS(magnitudes, rhythmRange) * 1.50
        let rawMid    = bandRMS(magnitudes, midRange) * 1.75

        if rawMid > midAgcPeak {
            midAgcPeak += (rawMid - midAgcPeak) * 0.10
        } else {
            midAgcPeak = max(0.014, midAgcPeak * 0.9965)
        }
        let midHarmonyNorm = min(1.0, rawMid / max(midAgcPeak, 0.014))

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
            smoothCentroidHz += (instantCentroid - smoothCentroidHz) * 0.22
        }

        let combinedLow = max(rawSub, max(rawKick, rawRhythm * 0.85))
        if combinedLow > agcPeak {
            agcPeak += (combinedLow - agcPeak) * 0.10
        } else {
            agcPeak = max(0.016, agcPeak * 0.9964)
        }

        let normFactor = 1.0 / max(agcPeak, 0.016)
        let subNorm    = min(1.0, rawSub * normFactor)
        let kickNorm   = min(1.0, rawKick * normFactor)
        let rhythmNorm = min(1.0, rawRhythm * normFactor)

        subAvg    = subAvg * 0.94 + subNorm * 0.06
        kickAvg   = kickAvg * 0.90 + kickNorm * 0.10
        rhythmAvg = rhythmAvg * 0.90 + rhythmNorm * 0.10

        let kickDelta = max(0, kickNorm - prevKickVal)
        let rhythmDelta = max(0, rhythmNorm - prevRhythmVal)
        prevKickVal = kickNorm
        prevRhythmVal = rhythmNorm

        var kickOnset: Float = 0
        if (now - lastKickOnsetTime) > 0.090,
           kickNorm > 0.21,
           kickNorm > kickAvg * 1.24 || (kickDelta > 0.088 && kickNorm > 0.28) {
            kickOnset = min(1.0, (kickNorm - kickAvg * 0.62) * 1.62 + kickDelta * 0.95)
            lastKickOnsetTime = now
        }

        var rhythmOnset: Float = 0
        if (now - lastRhythmOnsetTime) > 0.080,
           rhythmNorm > 0.20,
           rhythmNorm > rhythmAvg * 1.28 || (rhythmDelta > 0.082 && rhythmNorm > 0.26) {
            rhythmOnset = min(1.0, (rhythmNorm - rhythmAvg * 0.65) * 1.52 + rhythmDelta * 0.88)
            lastRhythmOnsetTime = now
        }

        // 3a. V4 Rolling ~2.5 s Energy-Contrast Drop-Bloom Detector (synchronized across VibeEngine + VibeLightEngine)
        let macroEnergy = min(1.0, subNorm * 0.48 + kickNorm * 0.36 + midHarmonyNorm * 0.16)
        shortDropEnergy += (macroEnergy - shortDropEnergy) * 0.12
        longDropBaseline += (macroEnergy - longDropBaseline) * 0.004 // ~2.5 s rolling window at 100 Hz
        dropWarmupFrames = min(120, dropWarmupFrames + 1)

        if dropWarmupFrames >= 55,
           (now - lastDropBloomTime) > 1.35,
           shortDropEnergy > 0.44,
           shortDropEnergy > max(0.08, longDropBaseline) * 1.68,
           (kickOnset > 0.22 || subNorm > 0.54) {
            let ratio = shortDropEnergy / max(0.08, longDropBaseline)
            dropBloomValue = min(1.0, max(0.45, (ratio - 1.50) * 0.92))
            lastDropBloomTime = now
        } else {
            dropBloomValue *= expf(-0.010 / 0.45)
            if dropBloomValue < 0.005 { dropBloomValue = 0 }
        }

        // 3a-mic. Live Mic Broadband Clap / Snap / Desk-Tap Trigger
        var clapOnset: Float = 0
        if isLiveMic {
            let broadbandRaw = bandRMS(magnitudes, binRange(250, 4500)) * 2.2
            let broadbandNorm = min(1.0, broadbandRaw / max(midAgcPeak, 0.012))
            let broadbandDelta = max(0, broadbandNorm - prevMicBroadband)
            prevMicBroadband = broadbandNorm

            if (now - lastClapOnsetTime) > 0.14 {
                if pendingClap >= 0.30 && (broadbandDelta > 0.10 || broadbandNorm > 0.38) {
                    clapOnset = min(1.0, max(pendingClap, broadbandDelta * 1.35))
                    lastClapOnsetTime = now
                } else if broadbandDelta > 0.34 && broadbandNorm > 0.52 {
                    clapOnset = min(1.0, broadbandDelta * 1.45)
                    lastClapOnsetTime = now
                }
            }
        }

        // 3b. CINEMA IMAX / DUALSENSE ENGINE (Cinema Mode ONLY — Zero Heap Allocations)
        //     • Uses true total band energy (sqrt(sumSq), not per-bin average) so wide speech bands
        //       compare fairly against narrow sub-bass LFE bands!
        //     • Strict < 78 Hz LFE band sits cleanly BELOW deep male voice fundamentals (90–140 Hz),
        //       so even deep male narrators stay serene while explosions, thunder, score & footsteps boom!
        var cinemaLFENorm: Float = 0
        var cinemaImpactNorm: Float = 0
        var cinemaDialogMaskOut: Float = 1.0

        if runCinemaDSP {
            computeMagnitudes2048(source: sideTimeBuffer, into: &sideMagnitudes)

            func bandTotalEnergy(_ spec: [Float], _ range: Range<Int>) -> Float {
                var sumSq: Float = 0
                for b in range {
                    let m = spec[b]
                    sumSq += m * m
                }
                return sqrtf(sumSq)
            }

            let lfeRange    = binRange(26, 78)     // Strictly below human vocal fundamentals (85+ Hz)!
            let impactRange = binRange(45, 155)    // Physical footstep / punch / slam thud zone
            let speechRange = binRange(260, 3200)  // Core human dialog formant band

            let lfeEnergy    = bandTotalEnergy(magnitudes, lfeRange)
            let impactEnergy = bandTotalEnergy(magnitudes, impactRange)

            // Center-panned dialog total energy (Wiener Mid/Side in 260–3,200 Hz)
            var speechSqSum: Float = 0
            for b in speechRange {
                let m = magnitudes[b]
                let s = sideMagnitudes[b]
                let midP = m * m
                let wiener = max(0.0, (midP - 1.15 * s * s) / (midP + 1e-12))
                speechSqSum += midP * wiener
            }
            let dialogEnergy = sqrtf(speechSqSum)

            // High-floor slow Cinema AGC: preserves theater dynamic contrast (quiet talking never boosted!)
            let cinemaPeakDrive = max(lfeEnergy * 1.25, impactEnergy * 0.95)
            if cinemaPeakDrive > cinemaAgcPeak {
                cinemaAgcPeak += (cinemaPeakDrive - cinemaAgcPeak) * 0.12
            } else {
                cinemaAgcPeak = max(0.095, cinemaAgcPeak * 0.9985)
            }

            let rawLFEGate      = lfeEnergy / max(cinemaAgcPeak, 0.095)
            let rawImpactScaled = impactEnergy / max(cinemaAgcPeak, 0.095)

            // Active Dialog Suppression:
            // Pure talking (female OR deep male) has strong dialogEnergy (260–3.2 kHz) and tiny < 78 Hz LFE.
            // Real explosions, score swells, footsteps & hits have strong < 78 Hz LFE OR low-impact dominance!
            let dialogToLFE    = dialogEnergy / max(lfeEnergy, 1e-5)
            let dialogToImpact = dialogEnergy / max(impactEnergy, 1e-5)
            let hasRealLFE     = lfeEnergy > 0.032 && dialogToLFE < 1.85
            let hasLowImpact   = impactEnergy > 0.045 && dialogToImpact < 0.72 && lfeEnergy > 0.014
            let isPureDialog   = !hasRealLFE && !hasLowImpact && (dialogEnergy > 0.015 || dialogToLFE > 1.85)

            let targetDialogGate: Float = isPureDialog ? 0.0 : 1.0
            let gateCoeff: Float = targetDialogGate > smoothDialogGate ? 0.72 : 0.42
            smoothDialogGate += (targetDialogGate - smoothDialogGate) * gateCoeff
            cinemaDialogMaskOut = smoothDialogGate

            // LFE theater rumble (strictly gated above physical sub floor)
            let lfeAboveFloor = max(0.0, rawLFEGate - 0.12) / 0.88
            cinemaLFENorm = min(1.0, lfeAboveFloor * smoothDialogGate)

            // Physical shockwave / footstep / punch impulse
            let gatedImpact = rawImpactScaled * smoothDialogGate
            cinemaImpactAvg = cinemaImpactAvg * 0.92 + gatedImpact * 0.08
            let impactDelta = max(0, gatedImpact - prevCinemaImpact)
            prevCinemaImpact = gatedImpact

            if (now - lastCinemaImpactTime) > 0.075,
               smoothDialogGate > 0.55,
               gatedImpact > 0.18,
               gatedImpact > cinemaImpactAvg * 1.32 || (impactDelta > 0.12 && gatedImpact > 0.24) {
                cinemaImpactNorm = min(1.0, (gatedImpact - cinemaImpactAvg * 0.48) * 1.55 + impactDelta * 1.05)
                lastCinemaImpactTime = now
            }
        }

        // 4. VELVET VOICE VOCAL ARTICULATION ENGINE (Lyrics & Full Song ONLY — Zero Heap Allocations)
        //    Combines:
        //    • 21.3 ms (1024-pt) crisp phoneme window for razor-sharp syllables & consonants
        //    • Wiener stereo center isolation (|M|^2 - 1.25|S|^2) stripping wide instruments & bass
        //    • 512-pt Boersma Hann-normalized ACF + Octave-proof Harmonic-minus-Valley Comb pitch tracking
        //    • Tilt-matched Harmonic-Comb + 12 kHz Order-14 LPC ordered formant assignment (F1/F2 <= 2,320 Hz)
        //    • Onset-reset 3-frame median filter + warm 1,650–2,340 Hz airy consonant whisper detector
        var vocalNorm: Float = 0
        var syllableOnset: Float = 0
        var vocalTonality: Float = 0
        var isVoiced: Bool = false
        var consonantEnergy: Float = 0
        var consonantHz: Double = 2050.0
        var outF1Amp: Float = 0.55
        var outF2Amp: Float = 0.45
        var outF3Amp: Float = 0.0

        if runVocalDSP {
            // 4a. Fine 2048-pt Side FFT (for Boersma 512-pt pitch ACF & Harmonic-Comb accuracy) +
            //     Sharp 1024-pt (21.3 ms) Mid & Side FFTs (for razor-sharp phoneme LPC & consonant timing!)
            computeMagnitudes2048(source: sideTimeBuffer, into: &sideMagnitudes)
            computeLatestMagnitudes1024(source2048: timeBuffer, into: &vocalMidMag1024)
            computeLatestMagnitudes1024(source2048: sideTimeBuffer, into: &vocalSideMag1024)

            let evalHalf = evalFFTSize / 2 // 256 bins at 23.4 Hz (0..6 kHz)
            let acfHalf  = acfFFTSize / 2  // 128 bins at 46.9 Hz (0..6 kHz)
            let phonemeBinHz = sampleRate / Double(vocalFFTSize) // ~46.875 Hz
            let fsEff = phonemeBinHz * Double(acfFFTSize)        // ~12,000 Hz effective vocal fs

            // Build fine (23.4 Hz) Wiener center vocal spectrum (140 Hz – 5,600 Hz) + 512-pt Pitch Power
            acfReal512[0] = 0
            for b in 1..<evalHalf {
                let freq = Double(b) * binHz
                if freq < 140.0 || freq > 5600.0 {
                    centerVocalFine[b] = 0
                    acfReal512[b] = 0
                    continue
                }
                let m = magnitudes[b]
                let s = sideMagnitudes[b]
                let midP = m * m
                let wiener = max(0.0, (midP - 1.25 * s * s) / (midP + 1e-12))
                var bp: Float = 1.0
                if freq < 210.0 { bp = Float((freq - 140.0) / 70.0) }
                else if freq > 4600.0 { bp = Float((5600.0 - freq) / 1000.0) }
                let v = m * sqrtf(wiener) * bp
                centerVocalFine[b] = v
                // Pitch ACF strictly uses 150–3,200 Hz harmonics (immune to bass < 140 Hz & hi-hats > 3.2 kHz)
                acfReal512[b] = (freq <= 3200.0) ? (v * v) : 0
            }

            // Build razor-sharp 21.3 ms (46.9 Hz) Wiener center phoneme spectrum (140 Hz – 5,600 Hz smooth taper,
            // no artificial brick wall at 4.3 kHz so all 14 LPC poles lock cleanly onto F1, F2, F3!)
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

            // 4b. Aliasing-Free 512-pt Boersma Hann-Normalized Pitch ACF + Octave-Proof Harmonic-minus-Valley Comb
            inversePower512ToACF(into: &pitchACF512)
            let acfZero = max(pitchACF512[0], 1e-12)
            let minLag = max(4, Int(floor(fsEff / 400.0)))         // ~30 (400 Hz)
            let maxLag = min(evalHalf - 8, Int(ceil(fsEff / 85.0))) // ~141 (85 Hz) << 512 (zero wrap-around!)

            var bestPitchHz = trackedF0
            var bestACFPeak: Float = 0
            var bestCombinedPitchScore: Float = -1

            if minLag < maxLag {
                for lag in minLag...maxLag {
                    let rawR = pitchACF512[lag] / acfZero
                    let hannNorm = Float(max(0.35, Self.hannWindowACF(Double(lag) / Double(evalFFTSize))))
                    let r = max(0, min(1.0, rawR / hannNorm))
                    let candF0 = fsEff / Double(lag)

                    // Octave-proof Harmonic-minus-Valley Comb:
                    // Real f0 has peaks at h*f0 AND deep empty valleys at (h + 0.5)*f0!
                    // Double-pitch 2*f0 hits odd harmonics in its valleys -> penalized cleanly!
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

                    let octDist = abs(log2(candF0 / max(80.0, trackedF0)))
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

            // 4c. Pre-Emphasized (0.94 tilt — matching nospeaker!) 21.3 ms Phoneme LPC (Order 14 @ 12 kHz)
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

            // Evaluate 1 / |A(e^jw)| on 512-pt fine grid (256 bins at 23.4 Hz spacing)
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
                    if b >= 9 && b < 172 && v > maxLPC { maxLPC = v }
                }
            } else {
                for b in 0..<evalHalf {
                    lpcEnvelope[b] = centerVocalFine[b]
                    if b >= 9 && b < 172 && centerVocalFine[b] > maxLPC { maxLPC = centerVocalFine[b] }
                }
            }

            // 4d. Pre-Emphasized Harmonic-Comb Vocal Sieve (samples ONLY the singer's integer harmonics k * f0
            //     WITH the exact same 0.94 pre-emphasis tilt as LPC so F2 and F3 shine with full clarity!)
            for b in 0..<evalHalf { harmonicEnvelope[b] = 0 }
            let clampedPitch = max(85.0, min(390.0, bestPitchHz))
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

            // Fuse tilt-matched LPC vocal-tract curve + Harmonic-Comb vocal sieve!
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

            // 4e. Ordered Linguistic Formant Assignment (`F1 < F2`) on Fused Vocal-Tract Envelope
            let formants = extractOrderedFormants(binHz: binHz, pitchHz: clampedPitch)
            let rawF1Hz = formants.f1Hz
            let rawF1Amp = formants.f1Amp
            let rawF2Hz = formants.f2Hz
            let rawF2Amp = formants.f2Amp
            let rawF3Hz = formants.f3Hz

            // 4f. Vocal Presence, Tonality & Full-Band Center Sibilance/Plosive Detector (2.6–8.2 kHz!)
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

            // Measure vocal vowel energy on sharp 21.3 ms phoneme spectrum for instant syllable timing
            func phonemeBandRMS(_ loHz: Double, _ hiHz: Double) -> Float {
                let lo = max(1, Int(floor(loHz / phonemeBinHz)))
                let hi = min(acfHalf - 1, max(lo + 1, Int(ceil(hiHz / phonemeBinHz))))
                var s: Float = 0
                for b in lo..<hi { s += centerVocalPhoneme[b] * centerVocalPhoneme[b] }
                return sqrtf(s / Float(max(1, hi - lo)))
            }

            // Full-band center-panned sibilance & plosive scan (2,600–8,200 Hz on crisp 21.3 ms 1024-pt FFT):
            // Catches real English /s/ (4.5–8 kHz), /sh/ (2.6–5 kHz), /t, k, ch, f/ while rejecting wide stereo cymbals!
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
            // Compute wide stereo cymbal energy on the EXACT same 21.3 ms 1024-pt window as rawSibilantCenter
            // so brand-new hi-hat transients never outrun the 42.6 ms 2048-pt window!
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

            let vocalClean = combinedVocalRaw * drumRejectMask
            if vocalClean > vocalAgcPeak {
                vocalAgcPeak += (vocalClean - vocalAgcPeak) * 0.14
            } else {
                vocalAgcPeak = max(0.008, vocalAgcPeak * 0.9955)
            }

            vocalNorm = min(1.0, vocalClean / max(vocalAgcPeak, 0.008))
            vocalAvg = vocalAvg * 0.90 + vocalNorm * 0.10
            let vocalDelta = max(0, vocalNorm - prevVocalVal)
            prevVocalVal = vocalNorm

            // Independent Soft Airy Sibilance & Plosive Detector ("s, sh, t, k, ch, f, p")
            // Stricter wide-cymbal rejection (< 0.85) + vocal-context gating prevents instrumental
            // drum breaks & hi-hats from EVER firing static zaps, while mapping real speech sibilance
            // (2.6–8.2 kHz) into warm airy 1,650–2,340 Hz (zero 3–4 kHz screech!).
            let sibilantNorm = min(1.0, (rawSibilantCenter / max(vocalAgcPeak, 0.012)) * 0.82)
            let consonantDelta = max(0, sibilantNorm - prevConsonantVal)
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
            if isVoiced {
                lastVoicedVocalTime = now
            }

            if isUnvoicedConsonant || (!isVoiced && allowConsonant && sibilantNorm > 0.15) {
                consonantEnergy = min(1.0, sibilantNorm + consonantDelta * 0.42)
                if sibCentroidDen > 1e-10 {
                    // Map real acoustic sibilance (2.6–8.2 kHz) into warm, pleasant airy band (1,650–2,340 Hz)
                    let realCentroid = max(2600.0, min(8200.0, sibCentroidNum / sibCentroidDen))
                    let t = (realCentroid - 2600.0) / (8200.0 - 2600.0)
                    consonantHz = 1650.0 + t * 690.0
                }
            }

            // Zero-lag 3-frame median filter with INSTANT reset on fresh voiced syllable onsets!
            // Applies a smooth soft knee above 2,020 Hz on F2 so vowels stay distinct while strictly <= 2,320 Hz!
            if vocalNorm > 0.055 {
                let cF0 = max(85.0, min(340.0, bestPitchHz))
                let cF1 = max(235.0, min(920.0, rawF1Hz))
                let softF2: Double = rawF2Hz <= 2020.0
                    ? max(620.0, rawF2Hz)
                    : (2020.0 + 300.0 * tanh((rawF2Hz - 2020.0) / 480.0))
                let cF2 = max(620.0, min(2320.0, softF2))
                let cF3 = max(1750.0, min(2400.0, rawF3Hz))

                if isVoiced && !wasVoicedPrev {
                    if bestACFPeak > 0.22 {
                        medF0.reset(cF0)
                        trackedF0 = cF0
                    }
                    medF1.reset(cF1); trackedF1 = cF1
                    medF2.reset(cF2); trackedF2 = cF2
                    medF3.reset(cF3); trackedF3 = cF3
                } else {
                    if bestACFPeak > 0.22 {
                        trackedF0 = medF0.push(cF0)
                    }
                    trackedF1 = medF1.push(cF1)
                    trackedF2 = medF2.push(cF2)
                    trackedF3 = medF3.push(cF3)
                }
            }
            wasVoicedPrev = isVoiced

            // Pure F1 + F2 Velvet Voice normalization (retires screechy 3–4 kHz F3)
            let ampSum = max(rawF1Amp + rawF2Amp, 1e-6)
            outF1Amp = rawF1Amp / ampSum
            outF2Amp = rawF2Amp / ampSum
            outF3Amp = 0.0

            if (now - lastSyllableOnsetTime) > 0.065,
               vocalNorm > 0.14,
               vocalNorm > vocalAvg * 1.16 || (vocalDelta > 0.08 && vocalNorm > 0.20) {
                syllableOnset = min(1.0, (vocalNorm - vocalAvg * 0.54) * 1.52 + vocalDelta * 0.90)
                lastSyllableOnsetTime = now
            }
        }

        // 5. Symmetrical 21-bar visualizer (ONLY computed while the menu popover is open -> zero background CPU/allocations!)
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
                    let rawBar = bandRMS(centerVocalFine, loB..<hiB) / max(vocalAgcPeak, 0.009) * 1.38
                    let shaped = min(1.0, powf(max(0, rawBar), 0.78))
                    target = max(shaped, offset <= 3 ? max(syllableOnset, consonantEnergy * 0.7) * (1.0 - frac * 1.25) : 0)

                case .fullSong:
                    if offset <= 3 {
                        let subFrac = Float(offset) / 4.0
                        let lo = 28.0 * pow(7.0, Double(subFrac))
                        let hi = 28.0 * pow(7.0, Double(min(1.0, subFrac + 0.28)))
                        let rawBar = bandRMS(magnitudes, binRange(lo, hi)) * normFactor * 1.65
                        target = max(min(1.0, powf(max(0, rawBar), 0.85)), kickOnset * (1.0 - subFrac * 0.55))
                    } else {
                        let vocFrac = Float(offset - 4) / Float(max(1, halfBars - 4))
                        let lo = 240.0 * pow(14.5, Double(vocFrac))
                        let hi = 240.0 * pow(14.5, Double(min(1.0, vocFrac + 0.18)))
                        let loB = max(1, Int(floor(lo / binHz)))
                        let hiB = min(centerVocalFine.count - 1, max(loB + 1, Int(ceil(hi / binHz))))
                        let rawBar = bandRMS(centerVocalFine, loB..<hiB) / max(vocalAgcPeak, 0.009) * 1.32
                        target = max(min(1.0, powf(max(0, rawBar), 0.82)), syllableOnset * 0.58)
                    }

                case .cinema:
                    let lo = 28.0 * pow(14.0, Double(frac))
                    let hi = 28.0 * pow(14.0, Double(min(1.0, frac + 0.14)))
                    let rawBar = bandRMS(magnitudes, binRange(lo, hi)) / max(cinemaAgcPeak, 0.048) * 1.45 * cinemaDialogMaskOut
                    let shaped = min(1.0, powf(max(0, rawBar), 0.88))
                    target = max(shaped, offset <= 4 ? max(cinemaImpactNorm, cinemaLFENorm * 0.85) * (1.0 - frac * 1.3) : 0)

                case .bass, .ringtone:
                    let lo = 28.0 * pow(22.0, Double(frac))
                    let hi = 28.0 * pow(22.0, Double(min(1.0, frac + 0.11)))
                    let rawBar = bandRMS(magnitudes, binRange(lo, hi)) * normFactor * (1.85 - frac * 0.55)
                    let shaped = min(1.0, powf(max(0, rawBar), 0.85))
                    target = max(shaped, offset <= 3 ? kickOnset * (1.0 - frac * 1.5) : 0)
                }

                let rightIdx = centerIdx + offset
                let leftIdx  = centerIdx - offset
                let current  = visualBars[rightIdx]
                let coeff: Float = target > current ? 0.54 : 0.20
                let nextVal = current + (target - current) * coeff
                visualBars[rightIdx] = nextVal
                visualBars[leftIdx]  = nextVal
            }
        }

        let frame = TactileFrame(
            subBass: vibeSanitizeFloat(subNorm, min: 0, max: 1),
            kickEnergy: vibeSanitizeFloat(kickNorm, min: 0, max: 1),
            rhythmEnergy: vibeSanitizeFloat(rhythmNorm, min: 0, max: 1),
            midHarmony: vibeSanitizeFloat(midHarmonyNorm, min: 0, max: 1),
            kickOnset: vibeSanitizeFloat(kickOnset, min: 0, max: 1),
            rhythmOnset: vibeSanitizeFloat(rhythmOnset, min: 0, max: 1),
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
            vocalPitchHz: vibeSanitizeDouble(trackedF0, min: 85, max: 390, fallback: 165),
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
            spectrum: computeSpectrum ? visualBars : Self.zeroSpectrum,
            isSilent: false
        )
        return frame
    }

    private func emitState(_ state: CaptureState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }
}
