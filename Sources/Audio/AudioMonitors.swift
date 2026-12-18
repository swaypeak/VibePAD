// AudioMonitors.swift
// VibePAD V5 — Event-Driven CoreAudio System Monitors (Zero Polling)
//
// Modularized out of V4's monolithic AudioAnalyzer.swift:
// - SharedCoreAudioProcessList (#119): single 40 ms-debounced kAudioHardwarePropertyProcessObjectList
//   snapshot shared by RingtoneMonitor & AppFocusMonitor (halving IPC scans on process churn).
// - CallActivityMonitor: zero-polling default-input running monitor.
// - OutputRouteMonitor (#110): true Headphone classification excluding HDMI, DisplayPort,
//   AirPlay/HomePod, Virtual drivers, and Bluetooth speakers.
// - RingtoneMonitor (#113): anti-hijack filter stopping Discord/Slack/WhatsApp/Telegram media
//   playback from triggering Ringtone Sync.
// - AppFocusMonitor (#109): browser helper PID hot-refresh + >= 350 ms chime sustain guard.

import AppKit
import CoreAudio
import Foundation
import QuartzCore

// MARK: - Shared 40 ms-Debounced CoreAudio Process Snapshot (#119)

final class SharedCoreAudioProcessList: @unchecked Sendable {
    static let shared = SharedCoreAudioProcessList()

    private let queue = DispatchQueue(label: "com.vibepad.processlist", qos: .utility)
    private var subscribers: [UUID: @Sendable ([AudioObjectID]) -> Void] = [:]
    private var systemListener: AudioObjectPropertyListenerBlock?
    private var pendingRefresh: DispatchWorkItem?
    private var cachedSnapshot: [AudioObjectID] = []
    private var lastFetchTime: CFTimeInterval = 0

    func subscribe(_ handler: @escaping @Sendable ([AudioObjectID]) -> Void) -> UUID {
        let token = UUID()
        queue.async { [weak self] in
            guard let self else { return }
            let wasEmpty = self.subscribers.isEmpty
            self.subscribers[token] = handler
            if wasEmpty {
                self.installSystemListenerLocked()
                self.cachedSnapshot = Self.fetchProcessObjectList()
                self.lastFetchTime = CACurrentMediaTime()
            } else if CACurrentMediaTime() - self.lastFetchTime > 0.040 {
                self.cachedSnapshot = Self.fetchProcessObjectList()
                self.lastFetchTime = CACurrentMediaTime()
            }
            let snap = self.cachedSnapshot
            handler(snap)
        }
        return token
    }

    func unsubscribe(_ token: UUID) {
        queue.sync {
            subscribers.removeValue(forKey: token)
            if subscribers.isEmpty {
                pendingRefresh?.cancel()
                pendingRefresh = nil
                removeSystemListenerLocked()
            }
        }
    }

    /// Synchronous read using the cached list if younger than 40 ms.
    func currentSnapshot(forceRefresh: Bool = false) -> [AudioObjectID] {
        queue.sync {
            let now = CACurrentMediaTime()
            if forceRefresh || cachedSnapshot.isEmpty || (now - lastFetchTime) > 0.040 {
                cachedSnapshot = Self.fetchProcessObjectList()
                lastFetchTime = now
            }
            return cachedSnapshot
        }
    }

    private func installSystemListenerLocked() {
        guard systemListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleDebouncedBroadcastLocked()
        }
        systemListener = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
    }

    private func removeSystemListenerLocked() {
        guard let block = systemListener else { return }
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
        systemListener = nil
    }

    private func scheduleDebouncedBroadcastLocked() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.subscribers.isEmpty else { return }
            self.pendingRefresh = nil
            self.cachedSnapshot = Self.fetchProcessObjectList()
            self.lastFetchTime = CACurrentMediaTime()
            let snap = self.cachedSnapshot
            let handlers = Array(self.subscribers.values)
            for h in handlers { h(snap) }
        }
        pendingRefresh = work
        queue.asyncAfter(deadline: .now() + .milliseconds(40), execute: work)
    }

    static func fetchProcessObjectList() -> [AudioObjectID] {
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
        return processIDs.filter { $0 != kAudioObjectUnknown }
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

// MARK: - Event-Driven True Headphone Output Route Monitor (#110, Zero Polling)

final class OutputRouteMonitor: @unchecked Sendable {
    var onHeadphonesStateChange: (@Sendable (Bool) -> Void)?
    /// Fires on any default output device change (used by VibeLink to refresh BT/HAL latency).
    var onOutputDeviceChanged: (@Sendable () -> Void)?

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

        DispatchQueue.main.async { [weak self] in
            self?.onOutputDeviceChanged?()
        }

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

    /// True Headphone classifier (#110): excludes HDMI, DisplayPort, AirPlay/HomePod, Virtual drivers,
    /// and Bluetooth/external speakers while accurately detecting wired 3.5 mm headphones, AirPods,
    /// Bluetooth headphones/earbuds, and USB headphone DACs/headsets.
    static func classifyIsHeadphoneOutput(
        transport: UInt32,
        dataSource: UInt32?,
        uid: String?,
        name: String?
    ) -> Bool {
        let lowerUID = (uid ?? "").lowercased()
        let lowerName = (name ?? "").lowercased()
        let combined = lowerUID + " " + lowerName

        let explicitHeadphoneKeywords = [
            "headphone", "headset", "airpod", "earpod", "earbud", "earphone",
            "beats", "buds", "iem", "wh-1000", "wf-1000", "quietcomfort", "qc35", "qc45",
            "momentum", "bose nc", "px7", "px8", "sennheiser", "beyerdynamic", "ath-m"
        ]
        let nonHeadphoneSpeakerKeywords = [
            "speaker", "soundbar", "homepod", "sonos", "soundlink", "jbl flip",
            "jbl charge", "jbl pulse", "jbl xtreme", "jbl go", "jbl clip",
            "ue boom", "megaboom", "marshall", "echo dot", "display", "monitor",
            "tv", "projector", "hdmi", "blackhole", "loopback", "soundflower",
            "vb-cable", "virtual", "teams audio", "zoom audio", "iphone", "ipad", "car"
        ]

        let hasHeadphoneHint = explicitHeadphoneKeywords.contains { combined.contains($0) }
        let hasSpeakerHint = nonHeadphoneSpeakerKeywords.contains { combined.contains($0) }

        // 1. Explicitly non-headphone transports (#110)
        switch transport {
        case kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeAirPlay,
             kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeAggregate:
            return false
        default:
            break
        }

        // 2. Built-in Mac audio: true ONLY when 3.5 mm headphone jack is active (not internal speakers)
        if transport == kAudioDeviceTransportTypeBuiltIn {
            if let ds = dataSource {
                let internalSpeakerCode: UInt32 = 0x6973706B // 'ispk'
                let headphoneCode: UInt32 = 0x6864706E       // 'hdpn'
                if ds == headphoneCode { return true }
                if ds == internalSpeakerCode { return false }
            }
            if hasHeadphoneHint { return true }
            if hasSpeakerHint { return false }
            return false
        }

        // 3. Bluetooth / Bluetooth LE: true for headphones/earbuds, false for BT speakers/soundbars
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            if hasHeadphoneHint { return true }
            if hasSpeakerHint { return false }
            return true
        }

        // 4. USB / Thunderbolt / PCI / other external devices: true unless identified as speaker/display/virtual
        if hasHeadphoneHint { return true }
        if hasSpeakerHint { return false }
        return transport == kAudioDeviceTransportTypeUSB || transport == kAudioDeviceTransportTypeThunderbolt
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
        _ = AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &size, &transport)

        var dataSourceVal: UInt32?
        var dsRaw: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &dsAddr),
           AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dsRaw) == noErr {
            dataSourceVal = dsRaw
        }

        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let uidStr: String? = (AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &uidRef) == noErr)
            ? (uidRef?.takeRetainedValue() as String?)
            : nil

        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStr: String? = (AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &nameRef) == noErr)
            ? (nameRef?.takeRetainedValue() as String?)
            : nil

        return classifyIsHeadphoneOutput(
            transport: transport,
            dataSource: dataSourceVal,
            uid: uidStr,
            name: nameStr
        )
    }
}

// MARK: - Event-Driven Intrinsic Incoming Ringtone Monitor (#113 Anti-Hijack + #119 Shared Snapshot)

final class RingtoneMonitor: @unchecked Sendable {
    var onRingingProcessChange: (@Sendable (AudioObjectID?) -> Void)?

    /// Dedicated calling/telephony processes allowed to trigger Ringtone Sync.
    /// Excludes chat/media apps (Discord, Slack, WhatsApp, Telegram — #113) so watching a Discord
    /// stream or voice message never hijacks system haptics as an incoming call ringtone.
    private static let callBundlePrefixes: [String] = [
        "com.apple.facetime",
        "com.apple.telephonyutilities",
        "com.apple.callservicesd",
        "com.apple.avconferenced",
        "com.apple.communication",
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.cisco.webex",
        "com.skype.skype"
    ]

    private static let mediaHijackExcludedPrefixes: [String] = [
        "com.hnc.discord",
        "com.tinyspeck.slackmacgap",
        "net.whatsapp.whatsapp",
        "ru.keepcoder.telegram",
        "org.telegram."
    ]

    private let queue = DispatchQueue(label: "com.vibepad.ringtonemonitor", qos: .utility)
    private var isMonitoring: Bool = false
    private var sharedListToken: UUID?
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
        sharedListToken = SharedCoreAudioProcessList.shared.subscribe { [weak self] processIDs in
            guard let self else { return }
            self.queue.async {
                self.refreshWatchedProcesses(processIDs: processIDs)
            }
        }
    }

    private func stopInternal() {
        guard isMonitoring else { return }
        isMonitoring = false

        if let tok = sharedListToken {
            SharedCoreAudioProcessList.shared.unsubscribe(tok)
            sharedListToken = nil
        }

        detachAllProcessListeners()

        if lastReportedRingingID != nil {
            lastReportedRingingID = nil
            DispatchQueue.main.async { [weak self] in
                self?.onRingingProcessChange?(nil)
            }
        }
    }

    private func refreshWatchedProcesses(processIDs: [AudioObjectID]) {
        guard isMonitoring else { return }
        detachAllProcessListeners()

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

    static func isCallProcess(bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        if mediaHijackExcludedPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return false
        }
        return callBundlePrefixes.contains { lower.hasPrefix($0) }
    }
}

// MARK: - Event-Driven App Focus Monitor (#109 Browser Helper Hot-Refresh + >= 350 ms Chime Guard + #119)

final class AppFocusMonitor: @unchecked Sendable {
    var onFocusChange: (@Sendable (AppFocusSnapshot) -> Void)?

    struct WatchedEntry: Sendable {
        let objID: AudioObjectID
        let bundleID: String
        let family: String
        let displayLabel: String
        let isYouTubeDedicated: Bool
        let isDedicatedMedia: Bool
    }

    static let chimeSustainGuardSec: CFTimeInterval = 0.350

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
    private var sharedListToken: UUID?
    private var watchedListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var watchedEntries: [WatchedEntry] = []
    private var activeSinceByFamily: [String: CFTimeInterval] = [:]
    private var lockedFamily: String?
    private var lastPublished: AppFocusSnapshot = .empty
    private var pendingDropWork: DispatchWorkItem?
    private var pendingSustainRecheckWork: DispatchWorkItem?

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
                let snap = SharedCoreAudioProcessList.shared.currentSnapshot()
                self.refreshWatchedProcesses(processIDs: snap, immediateDrop: true)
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
                let snap = SharedCoreAudioProcessList.shared.currentSnapshot()
                self.refreshWatchedProcesses(processIDs: snap, immediateDrop: true)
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
            let pids = SharedCoreAudioProcessList.shared.currentSnapshot(forceRefresh: true)
            let entries = Self.enumerateMatchingEntries(for: inspectTarget, from: pids)
            var activeFamilies = Set<String>()
            for e in entries where Self.isOutputRunning(e.objID) {
                activeFamilies.insert(e.family)
            }
            let snap = Self.selectSnapshot(
                target: inspectTarget,
                entries: entries,
                activeFamilies: activeFamilies,
                lockedFamily: nil,
                activeSince: [:],
                now: CACurrentMediaTime()
            ).snapshot
            return (entries.count, snap)
        }
    }

    private func startInternal() {
        guard !isMonitoring else { return }
        isMonitoring = true
        lockedFamily = nil
        activeSinceByFamily.removeAll()

        sharedListToken = SharedCoreAudioProcessList.shared.subscribe { [weak self] processIDs in
            guard let self else { return }
            self.queue.async {
                self.refreshWatchedProcesses(processIDs: processIDs, immediateDrop: false)
            }
        }
    }

    private func stopInternal() {
        pendingDropWork?.cancel()
        pendingDropWork = nil
        pendingSustainRecheckWork?.cancel()
        pendingSustainRecheckWork = nil

        guard isMonitoring else { return }
        isMonitoring = false

        if let tok = sharedListToken {
            SharedCoreAudioProcessList.shared.unsubscribe(tok)
            sharedListToken = nil
        }

        detachAllProcessListeners()
        watchedEntries.removeAll()
        activeSinceByFamily.removeAll()
        lockedFamily = nil

        if lastPublished != .empty {
            lastPublished = .empty
            DispatchQueue.main.async { [weak self] in
                self?.onFocusChange?(.empty)
            }
        }
    }

    private func refreshWatchedProcesses(processIDs: [AudioObjectID], immediateDrop: Bool) {
        guard isMonitoring else { return }
        detachAllProcessListeners()

        // #109: Hot-refresh includes newly spawned browser helper PIDs immediately
        let entries = Self.enumerateMatchingEntries(for: target, from: processIDs)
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
            activeSince: activeSinceByFamily,
            now: now
        )

        // If a non-media candidate just started (< 350 ms), schedule a single recheck after sustain guard (#109)
        if selection.needsSustainRecheck {
            if pendingSustainRecheckWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isMonitoring else { return }
                    self.pendingSustainRecheckWork = nil
                    self.evaluateActiveFocus(immediateDrop: false)
                }
                pendingSustainRecheckWork = work
                queue.asyncAfter(deadline: .now() + .milliseconds(360), execute: work)
            }
        } else {
            pendingSustainRecheckWork?.cancel()
            pendingSustainRecheckWork = nil
        }

        lockedFamily = selection.winningFamily
        let snap = selection.snapshot

        if !snap.processIDs.isEmpty {
            pendingDropWork?.cancel()
            pendingDropWork = nil
            publishIfChanged(snap)
        } else if immediateDrop || lastPublished.processIDs.isEmpty {
            pendingDropWork?.cancel()
            pendingDropWork = nil
            publishIfChanged(.empty)
        } else {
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

    /// Pure deterministic focus selector with #109 `>= 350 ms` chime sustain guard.
    static func selectSnapshot(
        target: AppFocusTarget,
        entries: [WatchedEntry],
        activeFamilies: Set<String>,
        lockedFamily: String?,
        activeSince: [String: CFTimeInterval],
        now: CFTimeInterval
    ) -> (snapshot: AppFocusSnapshot, winningFamily: String?, needsSustainRecheck: Bool) {
        guard !entries.isEmpty, !activeFamilies.isEmpty else {
            return (.empty, nil, false)
        }

        switch target {
        case .appleMusic, .spotify:
            let ids = entries.map(\.objID).sorted()
            return (AppFocusSnapshot(processIDs: ids, activeAppLabel: target.shortBadge), entries.first?.family, false)

        case .youtube:
            let dedicatedActive = entries.filter { $0.isYouTubeDedicated && activeFamilies.contains($0.family) }
            if let fam = dedicatedActive.first?.family {
                let ids = entries.filter { $0.family == fam }.map(\.objID).sorted()
                return (AppFocusSnapshot(processIDs: ids, activeAppLabel: "YOUTUBE"), fam, false)
            }
            let chosenFam: String
            if let locked = lockedFamily, activeFamilies.contains(locked) {
                chosenFam = locked
            } else {
                chosenFam = activeFamilies.max { (activeSince[$0] ?? 0) < (activeSince[$1] ?? 0) } ?? activeFamilies.first!
            }
            let famEntries = entries.filter { $0.family == chosenFam }
            let ids = famEntries.map(\.objID).sorted()
            return (AppFocusSnapshot(processIDs: ids, activeAppLabel: "YOUTUBE"), chosenFam, false)

        case .playingNow:
            // Stay locked on currently playing app until it stops
            if let locked = lockedFamily, activeFamilies.contains(locked) {
                let famEntries = entries.filter { $0.family == locked }
                let ids = famEntries.map(\.objID).sorted()
                let label = famEntries.first?.displayLabel ?? "MEDIA"
                return (AppFocusSnapshot(processIDs: ids, activeAppLabel: label), locked, false)
            }

            // #109 Sustain guard: dedicated media locks immediately; non-media apps (e.g. notification
            // chimes from Slack/Mail/Discord) must sustain >= 350 ms before taking focus.
            var eligible = Set<String>()
            var waitingForSustain = false
            for fam in activeFamilies {
                let isDedicated = entries.contains { $0.family == fam && $0.isDedicatedMedia }
                if isDedicated {
                    eligible.insert(fam)
                } else {
                    let started = activeSince[fam] ?? now
                    if (now - started) >= chimeSustainGuardSec {
                        eligible.insert(fam)
                    } else {
                        waitingForSustain = true
                    }
                }
            }

            guard !eligible.isEmpty else {
                return (.empty, nil, waitingForSustain)
            }

            let chosenFam = eligible.max { lhs, rhs in
                let lhsMedia = entries.contains { $0.family == lhs && $0.isDedicatedMedia }
                let rhsMedia = entries.contains { $0.family == rhs && $0.isDedicatedMedia }
                if lhsMedia != rhsMedia { return !lhsMedia && rhsMedia }
                return (activeSince[lhs] ?? 0) < (activeSince[rhs] ?? 0)
            } ?? eligible.first!

            let famEntries = entries.filter { $0.family == chosenFam }
            let ids = famEntries.map(\.objID).sorted()
            let label = famEntries.first?.displayLabel ?? "MEDIA"
            return (AppFocusSnapshot(processIDs: ids, activeAppLabel: label), chosenFam, false)
        }
    }

    private static func enumerateMatchingEntries(for target: AppFocusTarget, from processIDs: [AudioObjectID]) -> [WatchedEntry] {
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
