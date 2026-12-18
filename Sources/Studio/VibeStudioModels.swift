// VibeStudioModels.swift
// VibePAD V5 — Vibe Studio Persistence, .vibepad Community Sharing (#81),
// Pre-Loaded Signature Rigs (#84), "Base From" Cloner (#112), Live HOLD A/B (#83),
// and Zero-Audio Internal Test Beat Synthesizer (#111).
//
// Architectural Rule:
//   Vibe Studio creates pure `Codable` configurations (`StudioPresetConfig`) consumed by
//   Vibe Intelligence -> Vibe Link -> VibeEngine + VibeLightEngine. It never spawns a
//   second hardware engine and never bypasses <= 0.90 / <= 0.48 safety caps.

import AppKit
import Foundation

// MARK: - Studio Scope Live Telemetry Snapshot (0% Closed-Tab CPU)

struct StudioScopeSnapshot: Sendable, Equatable {
    var scene: AudioEnvironmentScene = .neutral
    var beatBPM: Double = 0
    var beatPhase: Float = 0
    var beatConfidence: Float = 0
    var isDownbeat: Bool = false
    var riserTension: Float = 0
    var dropBloom: Float = 0
    var activeBluetoothDelayMs: Int = 0
    var sampleRateHz: Double = 48_000
    var engineFrequencyHz: Double = 0
    var engineOutputLevel: Float = 0
    var keyboardBrightnessPct: Int = 0
    var keyboardALSActive: Bool = true
    var isTestBeatRunning: Bool = false
    var isComparingBaseline: Bool = false

    static let idle = StudioScopeSnapshot()
}

// MARK: - .vibepad Community Preset Envelope (#81, Hostile-JSON-Safe)

struct VibePadPresetEnvelope: Codable, Equatable, Sendable {
    static let formatIdentifier = "vibepad-preset"
    static let maxImportBytes = 65_536 // 64 KB hard cap against oversized hostile payloads

    var format: String
    var schemaVersion: Int
    var preset: StudioPresetConfig

    init(preset: StudioPresetConfig) {
        self.format = Self.formatIdentifier
        self.schemaVersion = StudioPresetConfig.currentSchemaVersion
        self.preset = preset
    }
}

enum VibeStudioTransferError: Error, Equatable, Sendable {
    case payloadTooLarge
    case emptyPayload
    case invalidJSON
    case unsupportedFormat
    case fileWriteFailed
}

enum VibeStudioCodec {
    /// Exports a `StudioPresetConfig` as clean, human-readable `.vibepad` JSON data.
    static func encode(_ config: StudioPresetConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let envelope = VibePadPresetEnvelope(preset: config)
        return try encoder.encode(envelope)
    }

    static func encodeString(_ config: StudioPresetConfig) throws -> String {
        let data = try encode(config)
        guard let str = String(data: data, encoding: .utf8) else {
            throw VibeStudioTransferError.invalidJSON
        }
        return str
    }

    /// Hostile-JSON-safe decoder: accepts either a `VibePadPresetEnvelope` or a bare
    /// `StudioPresetConfig` JSON payload, enforces a 64 KB ceiling, rejects non-finite /
    /// malformed payloads, and guarantees every numeric field is clamped to safe hardware bounds.
    static func decode(_ data: Data) throws -> StudioPresetConfig {
        guard !data.isEmpty else { throw VibeStudioTransferError.emptyPayload }
        guard data.count <= VibePadPresetEnvelope.maxImportBytes else {
            throw VibeStudioTransferError.payloadTooLarge
        }
        let decoder = JSONDecoder()

        // 1. Try canonical envelope format first
        if let env = try? decoder.decode(VibePadPresetEnvelope.self, from: data) {
            guard env.format == VibePadPresetEnvelope.formatIdentifier else {
                throw VibeStudioTransferError.unsupportedFormat
            }
            guard env.schemaVersion >= 1, env.schemaVersion <= 99 else {
                throw VibeStudioTransferError.unsupportedFormat
            }
            return env.preset
        }

        // 2. Fallback: accept bare `StudioPresetConfig` object (must contain at least one known numeric or name key)
        guard let rawObj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = rawObj as? [String: Any] else {
            throw VibeStudioTransferError.invalidJSON
        }
        let knownKeys: Set<String> = [
            "name", "subWeight", "snapWeight", "vocalWeight",
            "dropBoost", "pitchBiasHz", "lightFloor", "lightContrastGamma"
        ]
        guard !knownKeys.isDisjoint(with: dict.keys) else {
            throw VibeStudioTransferError.unsupportedFormat
        }
        if let fmt = dict["format"] as? String, fmt != VibePadPresetEnvelope.formatIdentifier {
            throw VibeStudioTransferError.unsupportedFormat
        }
        do {
            return try decoder.decode(StudioPresetConfig.self, from: data)
        } catch {
            throw VibeStudioTransferError.invalidJSON
        }
    }

    static func decode(string: String) throws -> StudioPresetConfig {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            throw VibeStudioTransferError.emptyPayload
        }
        return try decode(data)
    }

    static func importFromFile(url: URL) throws -> StudioPresetConfig {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let fileSize = values?.fileSize, fileSize > VibePadPresetEnvelope.maxImportBytes {
            throw VibeStudioTransferError.payloadTooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Read 1 byte past the cap so oversized files are deterministically rejected without OOM
        let data = try handle.read(upToCount: VibePadPresetEnvelope.maxImportBytes + 1) ?? Data()
        return try decode(data)
    }

    static func exportToFile(_ config: StudioPresetConfig, url: URL) throws {
        let data = try encode(config)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw VibeStudioTransferError.fileWriteFailed
        }
    }
}

// MARK: - Studio Preset Store (Persistence, Starter Rigs #84, Cloner #112, A/B #83)

final class VibeStudioStore: @unchecked Sendable {
    static let maxSavedRigs = 48

    private let lock = NSLock()
    private let defaults: UserDefaults

    private var _savedConfigs: [StudioPresetConfig]
    private var _activeConfigID: UUID?
    private var _isComparingBaseline: Bool = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loaded = Self.loadSavedConfigs(from: defaults)
        self._savedConfigs = loaded
        if let rawID = defaults.string(forKey: VibeDefaultsKeys.studioActiveID),
           let parsed = UUID(uuidString: rawID),
           loaded.contains(where: { $0.id == parsed }) {
            self._activeConfigID = parsed
        } else {
            self._activeConfigID = nil
        }
    }

    private static func loadSavedConfigs(from defaults: UserDefaults) -> [StudioPresetConfig] {
        if let data = defaults.data(forKey: VibeDefaultsKeys.studioSavedConfigs),
           let decoded = try? JSONDecoder().decode([StudioPresetConfig].self, from: data),
           !decoded.isEmpty {
            return Array(decoded.prefix(maxSavedRigs))
        }
        // Seed the 3 pre-loaded signature rigs (#84) on fresh V5 installs
        let starters = StudioPresetConfig.starterRigs
        if let encoded = try? JSONEncoder().encode(starters) {
            defaults.set(encoded, forKey: VibeDefaultsKeys.studioSavedConfigs)
        }
        return starters
    }

    private func persistLocked() {
        if let data = try? JSONEncoder().encode(_savedConfigs) {
            defaults.set(data, forKey: VibeDefaultsKeys.studioSavedConfigs)
        }
        if let id = _activeConfigID {
            defaults.set(id.uuidString, forKey: VibeDefaultsKeys.studioActiveID)
        } else {
            defaults.removeObject(forKey: VibeDefaultsKeys.studioActiveID)
        }
    }

    var savedConfigs: [StudioPresetConfig] {
        lock.lock()
        defer { lock.unlock() }
        return _savedConfigs
    }

    var activeConfigID: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return _activeConfigID
    }

    /// Returns the currently armed Studio rig, or `nil` while `HOLD A/B` (#83) is comparing baseline.
    var effectiveActiveConfig: StudioPresetConfig? {
        lock.lock()
        defer { lock.unlock() }
        guard !_isComparingBaseline, let id = _activeConfigID else { return nil }
        return _savedConfigs.first(where: { $0.id == id })
    }

    /// Returns the selected rig even while `HOLD A/B` is temporarily previewing the built-in baseline.
    var armedConfigIgnoringAB: StudioPresetConfig? {
        lock.lock()
        defer { lock.unlock() }
        guard let id = _activeConfigID else { return nil }
        return _savedConfigs.first(where: { $0.id == id })
    }

    var isComparingBaseline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isComparingBaseline
    }

    func setComparingBaseline(_ comparing: Bool) {
        lock.lock()
        _isComparingBaseline = comparing
        lock.unlock()
    }

    func setActiveConfig(id: UUID?) {
        lock.lock()
        if let id, _savedConfigs.contains(where: { $0.id == id }) {
            _activeConfigID = id
        } else {
            _activeConfigID = nil
        }
        persistLocked()
        lock.unlock()
    }

    func config(withID id: UUID) -> StudioPresetConfig? {
        lock.lock()
        defer { lock.unlock() }
        return _savedConfigs.first(where: { $0.id == id })
    }

    @discardableResult
    func upsert(_ config: StudioPresetConfig, activate: Bool = false, persist: Bool = true) -> StudioPresetConfig {
        let sanitized = StudioPresetConfig(
            id: config.id,
            schemaVersion: StudioPresetConfig.currentSchemaVersion,
            name: config.name,
            subWeight: config.subWeight,
            snapWeight: config.snapWeight,
            vocalWeight: config.vocalWeight,
            dropBoost: config.dropBoost,
            pitchBiasHz: config.pitchBiasHz,
            lightFloor: config.lightFloor,
            lightContrastGamma: config.lightContrastGamma
        )
        lock.lock()
        if let idx = _savedConfigs.firstIndex(where: { $0.id == sanitized.id }) {
            _savedConfigs[idx] = sanitized
        } else {
            if _savedConfigs.count >= Self.maxSavedRigs {
                _savedConfigs.removeLast()
            }
            _savedConfigs.insert(sanitized, at: 0)
        }
        if activate {
            _activeConfigID = sanitized.id
        }
        if persist {
            persistLocked()
        }
        lock.unlock()
        return sanitized
    }

    func flushPersistence() {
        lock.lock()
        persistLocked()
        lock.unlock()
    }

    /// Duplicates an existing rig with a fresh UUID and `" Copy"` suffix.
    @discardableResult
    func duplicate(id: UUID, activate: Bool = true) -> StudioPresetConfig? {
        lock.lock()
        guard let src = _savedConfigs.first(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        let copy = StudioPresetConfig(
            id: UUID(),
            name: "\(src.name) Copy",
            subWeight: src.subWeight,
            snapWeight: src.snapWeight,
            vocalWeight: src.vocalWeight,
            dropBoost: src.dropBoost,
            pitchBiasHz: src.pitchBiasHz,
            lightFloor: src.lightFloor,
            lightContrastGamma: src.lightContrastGamma
        )
        if _savedConfigs.count >= Self.maxSavedRigs {
            _savedConfigs.removeLast()
        }
        _savedConfigs.insert(copy, at: 0)
        if activate { _activeConfigID = copy.id }
        persistLocked()
        lock.unlock()
        return copy
    }

    /// `"Base From"` built-in preset cloner (#112).
    @discardableResult
    func cloneFromBuiltIn(_ preset: FeelPreset, activate: Bool = true) -> StudioPresetConfig {
        let cloned = StudioPresetConfig.fromFeelPreset(preset)
        return upsert(cloned, activate: activate)
    }

    func delete(id: UUID) {
        lock.lock()
        _savedConfigs.removeAll(where: { $0.id == id })
        if _activeConfigID == id {
            _activeConfigID = nil
        }
        if _savedConfigs.isEmpty {
            _savedConfigs = StudioPresetConfig.starterRigs
        }
        persistLocked()
        lock.unlock()
    }

    /// Imports a `.vibepad` JSON payload, generating a fresh UUID if it collides with a starter rig ID
    /// (unless it's a brand-new UUID), persists, and activates it.
    @discardableResult
    func importConfig(from data: Data, activate: Bool = true) throws -> StudioPresetConfig {
        var imported = try VibeStudioCodec.decode(data)
        lock.lock()
        let collidesWithStarter = StudioPresetConfig.starterRigs.contains(where: { $0.id == imported.id })
        if collidesWithStarter || _savedConfigs.contains(where: { $0.id == imported.id }) {
            imported.id = UUID()
        }
        if _savedConfigs.count >= Self.maxSavedRigs {
            _savedConfigs.removeLast()
        }
        _savedConfigs.insert(imported, at: 0)
        if activate { _activeConfigID = imported.id }
        persistLocked()
        lock.unlock()
        return imported
    }

    @discardableResult
    func importConfig(fromFileURL url: URL, activate: Bool = true) throws -> StudioPresetConfig {
        let imported = try VibeStudioCodec.importFromFile(url: url)
        let data = try VibeStudioCodec.encode(imported)
        return try importConfig(from: data, activate: activate)
    }

    /// Copies a rig's `.vibepad` JSON onto the macOS clipboard.
    @MainActor
    static func copyToClipboard(_ config: StudioPresetConfig) -> Bool {
        guard let str = try? VibeStudioCodec.encodeString(config) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(str, forType: .string)
    }

    /// Reads and imports a `.vibepad` JSON string from the macOS clipboard.
    @MainActor
    func importFromClipboard(activate: Bool = true) throws -> StudioPresetConfig {
        guard let str = NSPasteboard.general.string(forType: .string) else {
            throw VibeStudioTransferError.emptyPayload
        }
        let parsed = try VibeStudioCodec.decode(string: str)
        let data = try VibeStudioCodec.encode(parsed)
        return try importConfig(from: data, activate: activate)
    }
}

// MARK: - Zero-Audio Internal Test Beat Synthesizer (#111)

/// Generates a musical 4-bar 122 BPM `TactileFrame` sequence (`100 Hz`) with zero audio capture:
/// - Bars 1–2: Punchy 808 kick (melodic glide `66 -> 82 -> 72 -> 64 Hz`) + crisp backbeat snare + hi-hat shimmer.
/// - Bar 3: Adds lush Velvet Voice vocal phrase + harmonic warmth so vocal weights can be auditioned.
/// - Bar 4: Builds `riserTension` + brief `preDropSilence` -> detonates `Drop-Bloom` on Bar 1 Beat 1!
struct StudioTestBeatSynthesizer: Sendable {
    static let defaultBPM: Double = 122.0

    private var elapsedSec: Double = 0
    private var lastBeatIndex: Int = -1
    private var lastSixteenthIndex: Int = -1
    private var kickDecay: Float = 0
    private var snareDecay: Float = 0
    private var dropDecay: Float = 0
    private var vocalEnv: Float = 0

    let bpm: Double

    init(bpm: Double = StudioTestBeatSynthesizer.defaultBPM) {
        self.bpm = max(70.0, min(180.0, bpm.isFinite ? bpm : Self.defaultBPM))
    }

    mutating func reset() {
        elapsedSec = 0
        lastBeatIndex = -1
        lastSixteenthIndex = -1
        kickDecay = 0
        snareDecay = 0
        dropDecay = 0
        vocalEnv = 0
    }

    mutating func nextFrame(dt: Double = 0.010, includeSpectrum: Bool = false) -> TactileFrame {
        let safeDt = Double(vibeSafeDt(dt))
        elapsedSec += safeDt

        let beatSec = 60.0 / bpm
        let totalBeats = elapsedSec / beatSec
        let beatIndex = Int(floor(totalBeats))
        let beatPhase = Float(totalBeats - floor(totalBeats))
        let barBeat = beatIndex % 4           // 0, 1, 2, 3
        let barIndex = (beatIndex / 4) % 4    // 0, 1, 2, 3
        let sixteenthIndex = Int(floor(totalBeats * 4.0))
        let sixteenthInBar = sixteenthIndex % 16

        let isNewBeat = (beatIndex != lastBeatIndex)
        let isNewSixteenth = (sixteenthIndex != lastSixteenthIndex)
        lastBeatIndex = beatIndex
        lastSixteenthIndex = sixteenthIndex

        let isDownbeat = isNewBeat && (barBeat == 0)

        // Riser tension builds during Bar 4 beats 1–3; brief pre-drop breath on Bar 4 last 16th
        let inRiserBar = (barIndex == 3)
        let riserTension: Float = inRiserBar ? min(1.0, max(0, (Float(barBeat) + beatPhase) / 3.65)) : 0
        let preDropSilence = inRiserBar && (barBeat == 3) && (beatPhase >= 0.62)

        var kickOnset: Float = 0
        var rhythmOnset: Float = 0
        var hiHatShimmer: Float = 0

        if !preDropSilence {
            // Four-on-the-floor + syncopated trap kick on 16th #10
            if isNewBeat && (barBeat == 0 || barBeat == 2 || (barIndex < 3 && barBeat == 3 && false)) {
                kickOnset = (barBeat == 0) ? 0.92 : 0.78
                kickDecay = max(kickDecay, kickOnset)
            } else if isNewSixteenth && sixteenthInBar == 10 && barIndex < 3 {
                kickOnset = 0.72
                kickDecay = max(kickDecay, kickOnset)
            }
            // Crisp backbeat snare on beats 2 and 4 (+ riser snare roll on Bar 4)
            if isNewBeat && (barBeat == 1 || barBeat == 3) {
                rhythmOnset = 0.84
                snareDecay = max(snareDecay, rhythmOnset)
            } else if inRiserBar && isNewSixteenth && barBeat >= 2 {
                rhythmOnset = 0.55 + 0.25 * riserTension
                snareDecay = max(snareDecay, rhythmOnset)
            }
            // Off-beat crisp hi-hat shimmer on odd 16ths
            if isNewSixteenth && (sixteenthInBar % 2 == 1) && kickOnset == 0 {
                hiHatShimmer = 0.52
            }
        }

        // Drop detonation right on Bar 1 Beat 1 after the Bar 4 riser!
        if isDownbeat && barIndex == 0 && beatIndex > 0 {
            dropDecay = 1.0
            kickOnset = 0.98
            kickDecay = 1.0
        }

        // Smooth continuous-time decay
        kickDecay *= expf(-Float(safeDt) / 0.145)
        snareDecay *= expf(-Float(safeDt) / 0.085)
        dropDecay *= expf(-Float(safeDt) / 0.420)

        // Melodic 808 bassline across the 4 bars
        let bassNotesHz: [Double] = [66.0, 82.4, 73.4, 62.0]
        let bassHz = bassNotesHz[barIndex]
        let subBass: Float = preDropSilence ? 0.0 : min(1.0, max(0.08, kickDecay * 0.88 + dropDecay * 0.25))

        // Vocal chorus showcase in Bar 2–3 (indices 1 & 2)
        let vocalTarget: Float = (barIndex == 1 || barIndex == 2) && !preDropSilence ? 0.68 : 0.06
        vocalEnv += (vocalTarget - vocalEnv) * min(1.0, Float(safeDt) / 0.12)
        let isVoiced = vocalEnv > 0.22
        let vibratoWave = isVoiced ? sinf(Float(elapsedSec * 2.0 * Double.pi * 5.6)) * 0.65 : 0.0

        var frame = TactileFrame()
        frame.subBass = subBass
        frame.kickEnergy = min(1.0, kickDecay * 0.92)
        frame.kickAvg = 0.42
        frame.rhythmEnergy = min(1.0, snareDecay * 0.88)
        frame.midHarmony = preDropSilence ? 0.08 : (0.34 + 0.25 * vocalEnv)
        frame.kickOnset = kickOnset
        frame.rhythmOnset = rhythmOnset
        frame.snareFlux = rhythmOnset * 0.92
        frame.bassCentroidHz = bassHz
        frame.melodic808Hz = bassHz
        frame.dropBloom = dropDecay
        frame.subBassTightness = 0.48
        frame.hiHatShimmer = hiHatShimmer
        frame.stereoWidth = (barIndex == 0 || barIndex == 2) ? 0.62 : 0.34
        frame.harmonicWarmth = vocalEnv * 0.45

        frame.vocalEnergy = vocalEnv
        frame.vocalTonality = isVoiced ? 0.82 : 0.0
        frame.vocalPitchHz = 220.0 + Double(vibratoWave) * 8.0
        frame.isVoiced = isVoiced
        frame.syllableOnset = (isVoiced && isNewBeat) ? 0.48 : 0.0
        frame.vibratoWave = vibratoWave
        frame.f1Hz = 520.0
        frame.f2Hz = 1480.0
        frame.f1Amp = 0.56
        frame.f2Amp = 0.44

        frame.beatBPM = bpm
        frame.beatPhase = beatPhase
        frame.isDownbeat = isDownbeat
        frame.beatConfidence = 0.94
        frame.onsetDensity = inRiserBar ? 0.78 : 0.44
        frame.swingRatio = 0.52
        frame.riserTension = riserTension
        frame.preDropSilence = preDropSilence
        frame.climaxLift = (barIndex == 0 && beatIndex > 0) ? 0.72 : 0.25

        frame.scene = AudioEnvironmentScene(
            dropWeight: dropDecay > 0.2 ? 0.85 : 0.35,
            grooveWeight: 0.75,
            vocalFocusWeight: isVoiced ? 0.62 : 0.10,
            cinemaActionWeight: 0.05,
            dialogueCalmWeight: 0.0,
            balladWeight: 0.08,
            climaxLift: frame.climaxLift,
            rockMetalWeight: 0.0,
            orchestralWeight: 0.0,
            ambientWeight: 0.0
        )

        frame.measuredDt = Float(safeDt)
        frame.sampleRateHz = 48_000
        frame.isSilent = false

        if includeSpectrum {
            var bars = [Float](repeating: 0, count: 21)
            for i in 0..<21 {
                let norm = Float(i) / 20.0
                let low = subBass * max(0, 1.0 - norm * 2.2)
                let mid = (snareDecay * 0.7 + vocalEnv * 0.55) * expf(-powf((norm - 0.48) * 3.8, 2))
                let hi = hiHatShimmer * max(0, (norm - 0.60) * 2.5)
                bars[i] = min(1.0, max(0, low + mid + hi))
            }
            frame.spectrum = bars
        } else {
            frame.spectrum = TactileFrame.emptySpectrum
        }
        return frame
    }
}

// MARK: - Nonisolated 100 Hz Studio Test Beat Runner (Zero @MainActor Trap in Swift 6)

/// Thread-safe, nonisolated 100 Hz background runner for `#111 Zero-Audio Test Beat`.
/// Owns its own serial GCD queue, `DispatchSourceTimer`, and `StudioTestBeatSynthesizer`
/// outside `@MainActor` isolation so Swift 6 runtime executor assertions can never trap.
final class StudioTestBeatRunner: @unchecked Sendable {
    struct Params: Sendable {
        var preset: FeelPreset
        var intensity: Float
        var editingRig: StudioPresetConfig
        var isComparingBaseline: Bool
        var keyboardLightEnabled: Bool
        var keyboardLightMode: KeyboardLightMode
        var keyboardBrightness: Float
        var keyboardKeepSoftBase: Bool
        var kbBrightnessRevision: UInt64
        var popoverOpen: Bool
    }

    struct UISnapshot: Sendable {
        var liveLevel: Float
        var liveHz: Double
        var liveBPM: Double
        var liveBeatConfidence: Float
        var beatPulse: Float
        var dropBloom: Float
        var keyboardLevel: Float
        var keyboardDropBloom: Float
        var spectrum: [Float]
        var scope: StudioScopeSnapshot
    }

    private let queue = DispatchQueue(label: "com.vibepad.studiotestbeat", qos: .userInteractive)
    private var lock = os_unfair_lock()
    private var params: Params
    private var isRunningFlag: Bool = false
    private var timer: DispatchSourceTimer?
    private var synth = StudioTestBeatSynthesizer()
    private var tickCounter: Int = 0
    private var smoothBeatFlash: Float = 0
    private var smoothDropFlash: Float = 0

    init(initialParams: Params) {
        self.params = initialParams
    }

    var isRunning: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return isRunningFlag
    }

    func updateParams(_ newParams: Params) {
        os_unfair_lock_lock(&lock)
        params = newParams
        os_unfair_lock_unlock(&lock)
    }

    func start(
        onAudioTick: @escaping @Sendable (_ frame: TactileFrame, _ params: Params) -> (trackLevel: Float, trackHz: Double, kbLevel: Float, kbBloom: Float),
        onSnapshot: @escaping @Sendable (UISnapshot) -> Void
    ) {
        queue.sync {
            if let existing = timer {
                existing.cancel()
                timer = nil
            }
            synth.reset()
            tickCounter = 0
            smoothBeatFlash = 0
            smoothDropFlash = 0
            os_unfair_lock_lock(&lock)
            isRunningFlag = true
            os_unfair_lock_unlock(&lock)

            let t = DispatchSource.makeTimerSource(flags: [], queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in
                self?.stepOnQueue(onAudioTick: onAudioTick, onSnapshot: onSnapshot)
            }
            timer = t
            t.resume()
        }
    }

    func stop() {
        queue.sync {
            if let existing = timer {
                existing.cancel()
                timer = nil
            }
            os_unfair_lock_lock(&lock)
            isRunningFlag = false
            os_unfair_lock_unlock(&lock)
        }
    }

    deinit {
        timer?.cancel()
    }

    private func stepOnQueue(
        onAudioTick: @Sendable (_ frame: TactileFrame, _ params: Params) -> (trackLevel: Float, trackHz: Double, kbLevel: Float, kbBloom: Float),
        onSnapshot: @Sendable (UISnapshot) -> Void
    ) {
        os_unfair_lock_lock(&lock)
        let running = isRunningFlag
        let p = params
        os_unfair_lock_unlock(&lock)
        guard running else { return }

        tickCounter &+= 1
        let pushUI = (tickCounter == 1) || (tickCounter % 4 == 0)
        let frame = synth.nextFrame(dt: 0.010, includeSpectrum: pushUI && p.popoverOpen)
        let metrics = onAudioTick(frame, p)

        smoothBeatFlash = max(smoothBeatFlash * 0.78, max(frame.kickOnset, frame.rhythmOnset))
        smoothDropFlash = max(smoothDropFlash * 0.86, frame.dropBloom)

        if pushUI {
            let scope = StudioScopeSnapshot(
                scene: frame.scene,
                beatBPM: frame.beatBPM,
                beatPhase: frame.beatPhase,
                beatConfidence: frame.beatConfidence,
                isDownbeat: frame.isDownbeat,
                riserTension: frame.riserTension,
                dropBloom: frame.dropBloom,
                activeBluetoothDelayMs: 0,
                sampleRateHz: 48_000,
                engineFrequencyHz: metrics.trackHz,
                engineOutputLevel: metrics.trackLevel,
                keyboardBrightnessPct: Int((metrics.kbLevel * 100).rounded()),
                keyboardALSActive: !p.keyboardLightEnabled,
                isTestBeatRunning: true,
                isComparingBaseline: p.isComparingBaseline
            )
            let snap = UISnapshot(
                liveLevel: min(1.0, metrics.trackLevel / 0.86),
                liveHz: metrics.trackHz,
                liveBPM: frame.beatBPM,
                liveBeatConfidence: frame.beatConfidence,
                beatPulse: smoothBeatFlash,
                dropBloom: smoothDropFlash,
                keyboardLevel: metrics.kbLevel,
                keyboardDropBloom: metrics.kbBloom,
                spectrum: frame.spectrum,
                scope: scope
            )
            onSnapshot(snap)
        }
    }
}
