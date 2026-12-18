// VibeTypes.swift
// VibePAD V5 — Stage-0 Canonical Cross-Module Contracts
//
// Pure Foundation + CoreAudio value types shared by every V5 module (Core, Audio, Trackpad,
// Lighting, Monitors, Studio, Telemetry, Updater, App, UI). Zero third-party dependencies.
// Hardware safety invariants (non-negotiable):
//   hardMaxLevel <= 0.90, Lyrics <= 0.48, 60...215 Hz tactile, <= 2,420 Hz Velvet Voice,
//   pulseMs in 3.0...40.0, normalized tone amplitudes == 1.0, finite sanitization everywhere.

import CoreAudio
import Foundation

// MARK: - Version & Safety Constants

let kVibePADVersionTag: String = "V5"
let kVibePADVersionString: String = "5.0.0"
let kVibePADBundleID: String = "com.vibepad.app"

let kVibeHardMaxLevel: Float = 0.90
let kVibeLyricsMaxLevel: Float = 0.48
let kVibeMinTactileHz: Double = 60.0
let kVibeMaxTactileHz: Double = 215.0
let kVibeMaxVocalHz: Double = 2420.0
let kVibeMinPulseMs: Double = 3.0
let kVibeMaxPulseMs: Double = 40.0

// MARK: - Finite & Clamp Safety Helpers

@inline(__always)
func vibeSanitizeFloat(_ value: Float, min lo: Float, max hi: Float, fallback: Float = 0) -> Float {
    guard value.isFinite else { return fallback }
    if value < lo { return lo }
    if value > hi { return hi }
    return value
}

@inline(__always)
func vibeSanitizeDouble(_ value: Double, min lo: Double, max hi: Double, fallback: Double = 0) -> Double {
    guard value.isFinite else { return fallback }
    if value < lo { return lo }
    if value > hi { return hi }
    return value
}

// MARK: - Popover Navigation (4 Top-Menu Tabs)

enum PopoverSection: String, CaseIterable, Identifiable, Sendable {
    case vibeHaptics = "vibeHaptics"
    case vibeLight   = "vibeLight"
    case vibeStudio  = "vibeStudio"
    case telemetry   = "telemetry"

    var id: String { rawValue }

    /// Migrates V4/legacy stored section raw values (`trackpad` / `keyboardLighting` / `vibeGames`).
    static func fromStored(_ raw: String?) -> PopoverSection {
        guard let raw else { return .vibeHaptics }
        if raw == "trackpad" { return .vibeHaptics }
        if raw == "keyboardLighting" { return .vibeLight }
        if raw == "vibeGames" { return .telemetry }
        return PopoverSection(rawValue: raw) ?? .vibeHaptics
    }

    var title: String {
        switch self {
        case .vibeHaptics: return "Vibe Haptics"
        case .vibeLight:   return "Vibe Light"
        case .vibeStudio:  return "Vibe Studio"
        case .telemetry:   return "Telemetry"
        }
    }

    var systemIcon: String {
        switch self {
        case .vibeHaptics: return "hand.tap"
        case .vibeLight:   return "keyboard"
        case .vibeStudio:  return "slider.horizontal.3"
        case .telemetry:   return "waveform.path.ecg"
        }
    }
}

// MARK: - App Themes (5 Theme Circles)

enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case blackWhite  = "blackWhite"
    case clear       = "clear"
    case accent      = "accent"
    case studioBlack = "studioBlack"
    case liquidGlass = "liquidGlass"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> AppTheme {
        guard let raw else { return .blackWhite }
        return AppTheme(rawValue: raw) ?? .blackWhite
    }

    var label: String {
        switch self {
        case .blackWhite:  return "Black & White"
        case .clear:       return "Clear Glass"
        case .accent:      return "System Accent"
        case .studioBlack: return "A25X Black Studio"
        case .liquidGlass: return "Liquid Glass"
        }
    }
}

// MARK: - Feel Presets (2 x 3 Grid, V4 Parity)

enum FeelPreset: String, CaseIterable, Identifiable, Sendable {
    case bassOnly   = "bassOnly"
    case rhythmBass = "rhythmBass"
    case cinema     = "cinema"
    case lyrics     = "lyrics"
    case fullSong   = "fullSong"
    case subtle     = "subtle"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> FeelPreset {
        guard let raw else { return .bassOnly }
        if raw == "lyricFeel" { return .lyrics }
        if raw == "rhythm" { return .rhythmBass }
        return FeelPreset(rawValue: raw) ?? .bassOnly
    }

    var title: String {
        switch self {
        case .bassOnly:   return "Bass Only"
        case .rhythmBass: return "Rhythm + Bass"
        case .cinema:     return "Cinema"
        case .lyrics:     return "Lyrics"
        case .fullSong:   return "Full Song"
        case .subtle:     return "Subtle"
        }
    }

    var subtitle: String {
        switch self {
        case .bassOnly:   return "Deep kicks & 808s"
        case .rhythmBass: return "Deep bass + crisp groove"
        case .cinema:     return "LFE rumble & action impacts"
        case .lyrics:     return "Soft, warm vocal articulation"
        case .fullSong:   return "Warm vocals + bass + beat"
        case .subtle:     return "Soft background pulse"
        }
    }

    /// Maximum safe actuator output ceiling for this preset (strictly <= 0.90).
    /// Lyrics stays strictly <= 0.48 so the trackpad glass radiates soft, rattle-free acoustic speech.
    var maxStrengthCap: Float {
        switch self {
        case .bassOnly:   return 0.90
        case .rhythmBass: return 0.90
        case .cinema:     return 0.90
        case .lyrics:     return 0.48
        case .fullSong:   return 0.86
        case .subtle:     return 0.52
        }
    }

    /// Whether AudioAnalyzer runs stereo Mid/Side 12 kHz LPC vocal formant & pitch extraction.
    var needsVocalDSP: Bool {
        self == .lyrics || self == .fullSong
    }

    /// Whether AudioAnalyzer runs Cinema IMAX LFE + dialog-rejection DSP.
    var needsCinemaDSP: Bool {
        self == .cinema
    }

    /// Whether VibeEngine runs the pitch-synchronous glottal vocal synthesizer loop.
    var usesPitchSyncVocalEngine: Bool {
        self == .lyrics || self == .fullSong
    }

    /// Whether AudioAnalyzer must compute the Side-channel FFT for this preset
    /// (Stereo Width bloom, Cinema dialog Wiener gate, Velvet Voice center isolation).
    /// `Bass Only` and `Subtle` skip the Side FFT entirely (Section 3.0.B #2).
    var needsSideFFT: Bool {
        self == .fullSong || self == .lyrics || self == .cinema
    }
}

// MARK: - Draw Textures (5, Strictly 60–215 Hz)

enum DrawTexture: String, CaseIterable, Identifiable, Sendable {
    case regular     = "regular"
    case microClicks = "microClicks"
    case elastic     = "elastic"
    case drumPads    = "drumPads"
    case ripple      = "ripple"

    var id: String { rawValue }

    /// V4 `"strings"` migrates gracefully to `.drumPads`.
    static func fromStored(_ raw: String?) -> DrawTexture {
        guard let raw else { return .regular }
        if raw == "strings" { return .drumPads }
        return DrawTexture(rawValue: raw) ?? .regular
    }

    var title: String {
        switch self {
        case .regular:     return "Regular"
        case .microClicks: return "Micro-Clicks"
        case .elastic:     return "Elastic"
        case .drumPads:    return "Drum Pads"
        case .ripple:      return "Ripple"
        }
    }

    var shortDescription: String {
        switch self {
        case .regular:     return "Adaptive pencil grain & glide"
        case .microClicks: return "Crisp mechanical distance ticks"
        case .elastic:     return "Pull tension ticks + release snap"
        case .drumPads:    return "4 silent drum pads on touchdown"
        case .ripple:      return "Concentric tap & drag ripples"
        }
    }
}

// MARK: - Keyboard Lighting Modes (2 x 3 Grid)

enum KeyboardLightMode: String, CaseIterable, Identifiable, Sendable {
    case musicGlow  = "musicGlow"
    case beatPulse  = "beatPulse"
    case cinemaGlow = "cinemaGlow"
    case vocalGlow  = "vocalGlow"
    case autoScene  = "autoScene"
    case calmBreath = "calmBreath"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> KeyboardLightMode {
        guard let raw else { return .musicGlow }
        return KeyboardLightMode(rawValue: raw) ?? .musicGlow
    }

    var title: String {
        switch self {
        case .musicGlow:  return "Music Glow"
        case .beatPulse:  return "Beat Pulse"
        case .cinemaGlow: return "Cinema Glow"
        case .vocalGlow:  return "Vocal Glow"
        case .autoScene:  return "Auto Scene"
        case .calmBreath: return "Calm Breath"
        }
    }

    var subtitle: String {
        switch self {
        case .musicGlow:  return "Full-range warm wave & drop blooms"
        case .beatPulse:  return "Crisp kick & snare groove pulses"
        case .cinemaGlow: return "Theater LFE rumble & calm dialogue"
        case .vocalGlow:  return "Shimmers with lead vocals & melody"
        case .autoScene:  return "Smart verse-to-drop morphing"
        case .calmBreath: return "Slow 5.6 s wave · zero audio capture"
        }
    }

    /// True for audio-reactive modes; Calm Breath needs zero system audio or mic capture.
    var needsAudioCapture: Bool {
        self != .calmBreath
    }

    /// True when AudioAnalyzer should compute center-vocal isolation for keyboard shimmer.
    var needsVocalDSP: Bool {
        self == .vocalGlow || self == .autoScene
    }

    /// True when AudioAnalyzer should run Cinema LFE + dialogue-suppression DSP.
    var needsCinemaDSP: Bool {
        self == .cinemaGlow
    }

    /// True when the Side-channel FFT is required (Stereo Bloom, Cinema Wiener gate, vocal isolation).
    var needsSideFFT: Bool {
        switch self {
        case .musicGlow, .autoScene, .cinemaGlow, .vocalGlow: return true
        case .beatPulse, .calmBreath:                         return false
        }
    }
}

// MARK: - Live Mic Filter

enum LiveMicFilterMode: String, CaseIterable, Identifiable, Sendable {
    case musicAndClaps = "musicAndClaps"
    case voiceAndAll   = "voiceAndAll"

    var id: String { rawValue }

    static func fromStored(_ raw: String?) -> LiveMicFilterMode {
        guard let raw else { return .musicAndClaps }
        return LiveMicFilterMode(rawValue: raw) ?? .musicAndClaps
    }

    var title: String {
        switch self {
        case .musicAndClaps: return "Music & Claps"
        case .voiceAndAll:   return "Voice & Everything"
        }
    }

    var shortDescription: String {
        switch self {
        case .musicAndClaps: return "Speech-gated for room music, claps & desk taps"
        case .voiceAndAll:   return "Open room microphone for voice, singing & instruments"
        }
    }
}

// MARK: - Capture & Visualizer Modes (V4 Parity)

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

// MARK: - App Focus (V4 Parity)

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

// MARK: - Updater State & Semantic Version (V4 Parity)

enum UpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case downloading(String)
    case verifying
    case installing(String)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .failed:
            return false
        }
    }

    var shortText: String? {
        switch self {
        case .idle:                return nil
        case .checking:            return "Checking..."
        case .upToDate:            return "Up to date ✓"
        case .downloading(let v):  return "Getting \(v)..."
        case .verifying:           return "Verifying..."
        case .installing(let v):   return "Installing \(v)..."
        case .failed(let msg):     return msg
        }
    }
}

struct SemVer: Comparable, Equatable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

// MARK: - Mac Haptics (18 Kinds, 8 Filter Categories — #91)

enum MacHapticCategory: String, CaseIterable, Identifiable, Sendable {
    case scroller          = "scroller"
    case screenEdge        = "screenEdge"
    case volumeBrightness  = "volumeBrightness"
    case spacesApps        = "spacesApps"
    case mediaTrack        = "mediaTrack"
    case powerBattery      = "powerBattery"
    case audioDisplay      = "audioDisplay"
    case drivesThemeWake   = "drivesThemeWake"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .scroller:         return "Scroller Detent"
        case .screenEdge:       return "Screen Edge Bumper"
        case .volumeBrightness: return "Volume & Brightness"
        case .spacesApps:       return "Spaces & App Switch"
        case .mediaTrack:       return "Media & Track Skip"
        case .powerBattery:     return "Charger & Battery"
        case .audioDisplay:     return "Audio & Monitor Dock"
        case .drivesThemeWake:  return "Drives, Theme & Wake"
        }
    }

    /// `Minimal` quick preset: only the always-useful core system moments.
    static let minimalSet: Set<MacHapticCategory> = [.volumeBrightness, .spacesApps, .powerBattery]
}

enum MacHapticKind: Sendable {
    case spaceSwipe
    case scrollDetent(velocity: Float)
    case screenEdgeBump(velocity: Float)
    case volumeStep(up: Bool, level: Float)
    case brightnessStep(up: Bool, level: Float)
    case muteToggle(muted: Bool)
    case appSwitch
    case sliderPreview
    case sliderDetent(atEndStop: Bool)
    case powerAdapterChanged(pluggedIn: Bool)
    case lowBatteryWarning(percent: Int)
    case trackChanged
    case playPauseToggled(playing: Bool)
    case audioRouteConnected
    case displayTopologyChanged
    case volumeMounted(mounted: Bool)
    case themeAppearanceFlipped
    case wakeGreeting

    var shortBadge: String {
        switch self {
        case .spaceSwipe:            return "SPACE"
        case .scrollDetent:          return "SCROLL"
        case .screenEdgeBump:        return "EDGE"
        case .volumeStep:            return "VOL"
        case .brightnessStep:        return "BRIGHT"
        case .muteToggle:            return "MUTE"
        case .appSwitch:             return "APP"
        case .sliderPreview:         return "PREVIEW"
        case .sliderDetent:          return "DETENT"
        case .powerAdapterChanged:   return "PWR"
        case .lowBatteryWarning:     return "BATT"
        case .trackChanged:          return "TRACK"
        case .playPauseToggled:      return "PLAY"
        case .audioRouteConnected:   return "AUDIO"
        case .displayTopologyChanged: return "DISP"
        case .volumeMounted:         return "DRIVE"
        case .themeAppearanceFlipped: return "THEME"
        case .wakeGreeting:          return "WAKE"
        }
    }

    /// Filter category for the `Events` checklist (#91). `nil` = always allowed (slider UI feedback).
    var category: MacHapticCategory? {
        switch self {
        case .scrollDetent:                              return .scroller
        case .screenEdgeBump:                            return .screenEdge
        case .volumeStep, .brightnessStep, .muteToggle:  return .volumeBrightness
        case .spaceSwipe, .appSwitch:                    return .spacesApps
        case .trackChanged, .playPauseToggled:           return .mediaTrack
        case .powerAdapterChanged, .lowBatteryWarning:   return .powerBattery
        case .audioRouteConnected, .displayTopologyChanged: return .audioDisplay
        case .volumeMounted, .themeAppearanceFlipped, .wakeGreeting: return .drivesThemeWake
        case .sliderPreview, .sliderDetent:              return nil
        }
    }

    /// `.sliderDetent` stays silent in the badge pill so dragging never spams text.
    var showsInBadgePill: Bool {
        if case .sliderDetent = self { return false }
        return true
    }
}

// MARK: - Vibe Intelligence Scene (Zero-Allocation Value Type)

struct AudioEnvironmentScene: Sendable, Equatable {
    var dropWeight: Float = 0
    var grooveWeight: Float = 0
    var vocalFocusWeight: Float = 0
    var cinemaActionWeight: Float = 0
    var dialogueCalmWeight: Float = 0
    var balladWeight: Float = 0
    var climaxLift: Float = 0
    var rockMetalWeight: Float = 0
    var orchestralWeight: Float = 0
    var ambientWeight: Float = 0

    static let neutral = AudioEnvironmentScene()
}

// MARK: - Vibe Studio Custom Rig (Codable, Schema v5)

struct StudioPresetConfig: Codable, Equatable, Identifiable, Sendable {
    static let currentSchemaVersion: Int = 5

    var id: UUID
    var schemaVersion: Int
    var name: String
    var subWeight: Float
    var snapWeight: Float
    var vocalWeight: Float
    var dropBoost: Float
    var pitchBiasHz: Float
    var lightFloor: Float
    var lightContrastGamma: Float

    enum CodingKeys: String, CodingKey {
        case id, schemaVersion, name, subWeight, snapWeight, vocalWeight
        case dropBoost, pitchBiasHz, lightFloor, lightContrastGamma
    }

    init(
        id: UUID = UUID(),
        schemaVersion: Int = StudioPresetConfig.currentSchemaVersion,
        name: String,
        subWeight: Float,
        snapWeight: Float,
        vocalWeight: Float,
        dropBoost: Float,
        pitchBiasHz: Float,
        lightFloor: Float,
        lightContrastGamma: Float
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.name = Self.sanitizedName(name)
        self.subWeight = vibeSanitizeFloat(subWeight, min: 0, max: 1, fallback: 0.5)
        self.snapWeight = vibeSanitizeFloat(snapWeight, min: 0, max: 1, fallback: 0.5)
        self.vocalWeight = vibeSanitizeFloat(vocalWeight, min: 0, max: 1, fallback: 0.5)
        self.dropBoost = vibeSanitizeFloat(dropBoost, min: 0, max: 1, fallback: 0.5)
        self.pitchBiasHz = vibeSanitizeFloat(pitchBiasHz, min: 60, max: 200, fallback: 78)
        self.lightFloor = vibeSanitizeFloat(lightFloor, min: 0, max: 1, fallback: 0.2)
        self.lightContrastGamma = vibeSanitizeFloat(lightContrastGamma, min: 0.8, max: 2.2, fallback: 1.35)
    }

    /// Hostile-JSON-safe decode: clamps every numeric field, truncates the name, and rejects
    /// unsupported schema versions.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        guard version >= 1, version <= 99 else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: c,
                debugDescription: "Unsupported StudioPresetConfig schemaVersion \(version)"
            )
        }
        let decodedID = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let rawName = try c.decodeIfPresent(String.self, forKey: .name) ?? "Custom Rig"
        self.init(
            id: decodedID,
            schemaVersion: version,
            name: rawName,
            subWeight: try c.decodeIfPresent(Float.self, forKey: .subWeight) ?? 0.5,
            snapWeight: try c.decodeIfPresent(Float.self, forKey: .snapWeight) ?? 0.5,
            vocalWeight: try c.decodeIfPresent(Float.self, forKey: .vocalWeight) ?? 0.5,
            dropBoost: try c.decodeIfPresent(Float.self, forKey: .dropBoost) ?? 0.5,
            pitchBiasHz: try c.decodeIfPresent(Float.self, forKey: .pitchBiasHz) ?? 78,
            lightFloor: try c.decodeIfPresent(Float.self, forKey: .lightFloor) ?? 0.2,
            lightContrastGamma: try c.decodeIfPresent(Float.self, forKey: .lightContrastGamma) ?? 1.35
        )
    }

    static func sanitizedName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = String(trimmed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        if cleaned.isEmpty { return "Custom Rig" }
        return String(cleaned.prefix(40))
    }

    // Stable IDs so the 3 signature rigs are never duplicated across launches.
    // swiftlint:disable force_unwrapping
    static let starterRigs: [StudioPresetConfig] = [
        StudioPresetConfig(
            id: UUID(uuidString: "5E1A0001-0000-4000-8000-0000000000A1")!,
            name: "808 Earthquake",
            subWeight: 0.96, snapWeight: 0.46, vocalWeight: 0.12, dropBoost: 0.92,
            pitchBiasHz: 66, lightFloor: 0.10, lightContrastGamma: 1.55
        ),
        StudioPresetConfig(
            id: UUID(uuidString: "5E1A0002-0000-4000-8000-0000000000A2")!,
            name: "Crispy Vinyl Pocket",
            subWeight: 0.52, snapWeight: 0.88, vocalWeight: 0.40, dropBoost: 0.38,
            pitchBiasHz: 112, lightFloor: 0.24, lightContrastGamma: 1.28
        ),
        StudioPresetConfig(
            id: UUID(uuidString: "5E1A0003-0000-4000-8000-0000000000A3")!,
            name: "Late-Night Desk Whisper",
            subWeight: 0.30, snapWeight: 0.20, vocalWeight: 0.58, dropBoost: 0.18,
            pitchBiasHz: 84, lightFloor: 0.30, lightContrastGamma: 1.10
        )
    ]
    // swiftlint:enable force_unwrapping

    /// "Base From" cloner (#112): seeds a rig from a built-in preset's tuning.
    static func fromFeelPreset(_ preset: FeelPreset) -> StudioPresetConfig {
        switch preset {
        case .bassOnly:
            return StudioPresetConfig(name: "Bass Only Copy", subWeight: 0.92, snapWeight: 0.18, vocalWeight: 0.0, dropBoost: 0.70, pitchBiasHz: 72, lightFloor: 0.16, lightContrastGamma: 1.45)
        case .rhythmBass:
            return StudioPresetConfig(name: "Rhythm + Bass Copy", subWeight: 0.74, snapWeight: 0.78, vocalWeight: 0.10, dropBoost: 0.62, pitchBiasHz: 90, lightFloor: 0.18, lightContrastGamma: 1.38)
        case .cinema:
            return StudioPresetConfig(name: "Cinema Copy", subWeight: 0.88, snapWeight: 0.40, vocalWeight: 0.0, dropBoost: 0.80, pitchBiasHz: 64, lightFloor: 0.05, lightContrastGamma: 1.50)
        case .lyrics:
            return StudioPresetConfig(name: "Lyrics Copy", subWeight: 0.10, snapWeight: 0.14, vocalWeight: 0.92, dropBoost: 0.12, pitchBiasHz: 120, lightFloor: 0.26, lightContrastGamma: 1.20)
        case .fullSong:
            return StudioPresetConfig(name: "Full Song Copy", subWeight: 0.66, snapWeight: 0.60, vocalWeight: 0.66, dropBoost: 0.55, pitchBiasHz: 96, lightFloor: 0.22, lightContrastGamma: 1.32)
        case .subtle:
            return StudioPresetConfig(name: "Subtle Copy", subWeight: 0.40, snapWeight: 0.22, vocalWeight: 0.20, dropBoost: 0.15, pitchBiasHz: 80, lightFloor: 0.28, lightContrastGamma: 1.15)
        }
    }
}

// MARK: - Tactile & Optical Frame (Single-Pass AudioAnalyzer -> VibeEngine + VibeLightEngine)

struct TactileFrame: Sendable {
    /// Shared zero-cost empty spectrum: 0 heap allocations whenever the popover is closed.
    static let emptySpectrum: [Float] = []

    // V4 parity core bands
    var subBass: Float = 0             // 28–86 Hz sustained energy (0...1)
    var kickEnergy: Float = 0          // 86–175 Hz punch energy (0...1)
    var kickAvg: Float = 0             // Slow-smoothed kick norm (genre gates, TinyML input)
    var rhythmEnergy: Float = 0        // Snare/clap body energy (0...1)
    var midHarmony: Float = 0          // 240–2,200 Hz warm melodic harmonics (0...1)
    var kickOnset: Float = 0           // Kick transient impulse (0...1)
    var rhythmOnset: Float = 0         // Percussive rhythm impulse (0...1)
    var bassCentroidHz: Double = 78    // Musical low-end centroid

    // Drop-Bloom & Live Mic triggers
    var dropBloom: Float = 0
    var clapOnset: Float = 0
    var isLiveMic: Bool = false
    var isCalibratingMic: Bool = false

    // Cinema IMAX / DualSense
    var cinemaLFE: Float = 0
    var cinemaImpact: Float = 0
    var cinemaDialogMask: Float = 1.0

    // Velvet Voice
    var vocalEnergy: Float = 0
    var syllableOnset: Float = 0
    var vocalTonality: Float = 0
    var vocalPitchHz: Double = 165     // Boersma/Comb pitch f0 (75–680 Hz in V5)
    var isVoiced: Bool = false
    var consonantEnergy: Float = 0
    var consonantHz: Double = 2050
    var f1Hz: Double = 500
    var f2Hz: Double = 1550
    var f3Hz: Double = 2350
    var f1Amp: Float = 0.55
    var f2Amp: Float = 0.45
    var f3Amp: Float = 0.0

    // Ringtone Sync
    var ringtoneEnergy: Float = 0
    var ringtoneCentroidNorm: Float = 0.5
    var ringtoneOnset: Float = 0

    // V5: Beat-Grid, Swing & Riser Countdown
    var beatBPM: Double = 0
    var beatPhase: Float = 0
    var isDownbeat: Bool = false
    var beatConfidence: Float = 0
    var onsetDensity: Float = 0        // #18
    var swingRatio: Float = 0.5        // #32 (0.5...0.72)
    var countdownPulse: Float = 0      // #120

    // V5: Drop & Pitch Dynamics
    var riserTension: Float = 0
    var preDropSilence: Bool = false
    var tapeStopDive: Float = 0        // #29
    var climaxLift: Float = 0          // #55
    var cymbalSatinTail: Float = 0     // #122

    // V5: Melodic 808, Studio, Live-Mic & Genre DSP
    var melodic808Hz: Double = 78      // 60...115
    var thinBassRestoration: Float = 0
    var subBassTightness: Float = 0    // #78
    var hiHatShimmer: Float = 0        // #15
    var stereoWidth: Float = 0         // #16
    var harmonicWarmth: Float = 0      // #17
    var vibratoWave: Float = 0         // #33/#36 (-1...1)
    var clapBrightness: Float = 0      // #35
    var snareFlux: Float = 0           // #92
    var guitarCrunch: Float = 0        // #65
    var orchestralSwell: Float = 0     // #66
    var pluckOnset: Float = 0          // #67
    var brickwallFlux: Float = 0       // #68
    var logDrumGlideHz: Double = 0     // #69
    var ambientDrift: Float = 0        // #70
    var roomInstrumentHz: Double = 0   // #121
    var beatboxSnap: Float = 0         // #121
    var scene: AudioEnvironmentScene = .neutral

    // V5: Timing & Capture Telemetry
    var measuredDt: Float = 0.010
    var activeBluetoothDelayMs: Int = 0
    var sampleRateHz: Double = 48_000

    var spectrum: [Float] = TactileFrame.emptySpectrum
    var isSilent: Bool = true
}

// MARK: - Draw Mode Telemetry (Multi-Finger Touch -> UI)

struct DrawTelemetry: Sendable {
    var activeFingers: Int = 0
    var outputLevel: Float = 0
    var frequencyHz: Double = 0
    var activePadIndex: Int = -1       // -1 none, 0 BL 808 Kick, 1 BR Snare, 2 TL Sub Tom, 3 TR Hi-Hat
    var rippleEnergy: Float = 0
    var ripplePhase: Float = 0
    var spectrum: [Float] = TactileFrame.emptySpectrum
}

// MARK: - Actuation Safety Verification Result (Testing & Invariant Enforcement)

struct SanitizedActuation: Sendable {
    let tones: [(hz: Double, amp: Double)]
    let durationMs: Double
    let level: Float
}

// MARK: - Persisted UserDefaults Keys & V4 -> V5 Migration

enum VibeDefaultsKeys {
    // V4 parity keys (unchanged)
    static let theme = "vibepad.theme"
    static let preset = "vibepad.preset"
    static let intensity = "vibepad.intensity"
    static let enabled = "vibepad.enabled"
    static let drawTexture = "vibepad.drawTexture"
    static let appFocusEnabled = "vibepad.appFocusEnabled"
    static let appFocusTarget = "vibepad.appFocusTarget"
    static let fourFingerTap = "vibepad.fourFingerTap"
    static let headphonesOnly = "vibepad.headphonesOnly"
    static let macHaptics = "vibepad.macHaptics"
    static let macHapticsIntensity = "vibepad.macHapticsIntensity"
    static let pauseOnCall = "vibepad.pauseOnCall"
    static let pauseInLowPowerMode = "vibepad.pauseInLowPowerMode"
    static let ringtoneSync = "vibepad.ringtoneSync"
    static let kbEnabled = "vibepad.kb.enabled"
    static let kbMode = "vibepad.kb.mode"
    static let kbSoftBase = "vibepad.kb.softBase"
    static let kbFourFingerTap = "vibepad.kb.fourFingerTap"
    static let kbPauseOnCall = "vibepad.kb.pauseOnCall"
    static let kbPauseInLowPowerMode = "vibepad.kb.pauseInLowPowerMode"
    static let focusPresetPrefix = "vibepad.focusPreset."

    // Onboarding
    static let v4FirstTimeSetupDone = "vibepad.v4.firstTimeSetupDone"
    static let v5FirstTimeSetupDone = "vibepad.v5.firstTimeSetupDone"

    // V5 keys
    static let liveMicFilter = "vibepad.liveMicFilter"
    static let macHapticsEnabledCategories = "vibepad.macHaptics.enabledCategories"
    static let btOffsetPrefix = "vibepad.btOffset."
    static let studioSavedConfigs = "vibepad.studio.savedConfigs"
    static let studioActiveID = "vibepad.studio.activeID"
    static let focusLightModePrefix = "vibepad.focusLightMode."
    static let focusStudioIDPrefix = "vibepad.focusStudioID."
    static let tasteProfile = "vibepad.intelligence.taste"
    static let section = "vibepad.section"

    /// Sanitizes an audio-device UID for safe use inside a UserDefaults key.
    static func btOffsetKey(forDeviceUID uid: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(uid.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return btOffsetPrefix + String(cleaned.prefix(96))
    }

    /// Idempotent V4 -> V5 migration:
    /// - existing V4 users skip onboarding (`v5.firstTimeSetupDone = true`),
    /// - stored V4 draw texture `"strings"` becomes `"drumPads"`,
    /// - stored V4 section `trackpad` / `keyboardLighting` map to the new tab names,
    /// - Studio signature rigs are seeded once.
    static func migrateV4ToV5IfNeeded(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: v5FirstTimeSetupDone) == nil, defaults.bool(forKey: v4FirstTimeSetupDone) {
            defaults.set(true, forKey: v5FirstTimeSetupDone)
        }
        if let tex = defaults.string(forKey: drawTexture), tex == "strings" {
            defaults.set(DrawTexture.drumPads.rawValue, forKey: drawTexture)
        }
        if let sec = defaults.string(forKey: section) {
            let migrated = PopoverSection.fromStored(sec)
            if migrated.rawValue != sec { defaults.set(migrated.rawValue, forKey: section) }
        }
        if defaults.object(forKey: studioSavedConfigs) == nil {
            if let data = try? JSONEncoder().encode(StudioPresetConfig.starterRigs) {
                defaults.set(data, forKey: studioSavedConfigs)
            }
        }
    }
}
