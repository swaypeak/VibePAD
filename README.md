<p align="center">
  <img src="docs/brand/icon.png" width="96" alt="VibePAD icon">
</p>

<h1 align="center">VibePAD</h1>

<p align="center">
  <b>Acoustics you can feel.</b><br>
  Turn your MacBook Force Touch trackpad and backlit keyboard into physical, music-synced surfaces.<br>
  Pure native Swift with zero third-party dependencies — no virtual audio drivers like BlackHole required.
</p>

<p align="center">
  <img alt="macOS 14.2+" src="https://img.shields.io/badge/macOS-14.2%2B-1d1d1f?logo=apple&logoColor=white">
  <img alt="Universal Binary arm64 and x86_64" src="https://img.shields.io/badge/universal-arm64%20%7C%20x86__64-0a84ff">
  <img alt="Swift Pure Native" src="https://img.shields.io/badge/Swift-zero%20dependencies-34c759?logo=swift&logoColor=white">
  <a href="https://github.com/swaypeak/VibePAD/releases/latest"><img alt="Release v4.0.0" src="https://img.shields.io/badge/release-v4.0.0-ff9f0a"></a>
  <a href="#license-and-attribution"><img alt="License MIT" src="https://img.shields.io/badge/license-MIT-ff9f0a"></a>
</p>

<p align="center">
  <a href="https://github.com/swaypeak/VibePAD/releases/latest">Download v4.0.0</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#modes">Modes</a> ·
  <a href="#install-from-source">Install</a> ·
  <a href="#hardware-and-compatibility">Compatibility</a> ·
  <a href="#version-milestones">Version Milestones</a> ·
  <a href="#license-and-attribution">License</a>
</p>

---

## Quick start

Download **[`VibePAD-v4.0.0.dmg`](https://github.com/swaypeak/VibePAD/releases/latest)**, drag **VibePAD.app** into **Applications**, and open it from your menu bar — or build directly from source:

```bash
git clone https://github.com/swaypeak/VibePAD && cd VibePAD
./build.sh && open build/VibePAD.app
```

On first launch, a short **First-Time Setup** walkthrough explains the local **System Audio Recording Only** permission and lets you demo both engines (or skip straight to the app with **I'll learn it myself**). No audio is ever recorded or sent anywhere, and there are zero background network calls until you click the corner self-updater.

*(Because the release is ad-hoc signed, if macOS Gatekeeper blocks the first launch, right-click **VibePAD.app** → **Open** or run `xattr -cr /Applications/VibePAD.app`.)*

### Dual engines, App Focus & Live Mic

- **Dual-engine popover (`Trackpad` · `Keyboard Lighting`):** Switch between Force Touch haptics and MacBook keyboard lighting inside one compact menu bar popover with zero extra windows. Both engines run together off **one shared 100 Hz DSP pass** (~`0.50%` combined CPU when active; `0.0%` CPU when idle or sleeping), or independently.
- **Native Mac Keyboard Sync (`CoreBrightness`):** VibePAD's `BRIGHTNESS` slider (`MAC SYNC`) stays 1:1 synchronized in both directions with macOS Control Center and your keyboard brightness keys (`100%` = true max brilliance), while keeping **Adjust keyboard brightness in low light** intact and restoring your exact brightness on pause, off, sleep, quit, or `SIGTERM`/`SIGINT`.
- **App Focus & per-app memory:** Isolate `Apple Music`, `Spotify`, `YouTube`, or `Playing Now` with CoreAudio process taps (`CATapDescription`), block system notification chimes, remember your preferred Feel preset per app, and tear down the tap automatically for `0%` CPU when that app pauses.
- **Live Mic & Clap Trigger:** Low-latency CoreAudio mic capture (auto-rebinding when AirPods or input devices change) with `0.5 s` automatic room noise-floor calibration and synchronized trackpad + keyboard light ripples when you clap or tap a beat.

## What's new in V4

| Addition | Details | Engine |
|---|---|---|
| **Keyboard Lighting** | 4 optical modes (`Music Glow`, `Beat Pulse`, `Vocal Glow`, `Calm Breath`) with Stevens' gamma scaling, Keep Soft Base Glow (`24%`), and zero-wear `commit: false` fades | `VibeLightEngine` |
| **Single-Pass 100 Hz DSP** | One shared `Accelerate`/`vDSP` FFT & envelope pass drives both trackpad haptics and keyboard lighting simultaneously | `AudioAnalyzer` |
| **Drop-Bloom Detector** | Rolling ~`2.5 s` energy-contrast detector triggers a synchronized `1.18×` swell across haptics and keyboard lighting when a drop hits | Shared DSP |
| **Live Mic + Mac Haptics** | Room mic mode with clap ripples plus a dedicated `Mac Haptics` intensity slider & 14-bar meter for Volume, Mute, Brightness, Space swipes, and App switches | `VibeEngine` |
| **One-Click Self-Updater** | Corner refresh button checks `releases/latest` on demand, verifies `CryptoKit` SHA-256 + `codesign`, atomically swaps `VibePAD.app`, and relaunches | `VibeUpdater` |

## How it works

```text
 System Audio (CATapDescription) ──┐
                                   ├──▶ AudioAnalyzer (100 Hz vDSP) ──┬──▶ VibeEngine (MultitouchSupport) ──▶ Force Touch Trackpad
 Live Mic (CoreAudio input) ───────┘    Mid/Side · F0/F1/F2 · Bloom   └──▶ VibeLightEngine (CoreBrightness) ──▶ Keyboard Backlight
```

1. **Capture without virtual drivers:** macOS 14.2+ CoreAudio Process Taps (`CATapDescription(stereoMixdownOfProcesses:)`) capture system or per-app audio locally with zero BlackHole or kernel extensions.
2. **Analyze in a single 100 Hz pass:** A zero-allocation stereo Mid/Side ring buffer feeds `Accelerate`/`vDSP` 2048-pt FFTs, onset detectors, `~2.5 s` Drop-Bloom contrast, and 1024-pt Velvet Voice pitch/formant tracking (`F1 + F2`).
3. **Actuate safely:** `VibeEngine` synthesizes normalized multi-tone waveforms via `MultitouchSupport.framework` (`MTActuator*`, direct-CF hot path), while `VibeLightEngine` drives `KeyboardBrightnessClient` with `commit: false` and finite/clamp guards.
4. **Sleep at 0% CPU:** Auto-Sleep cancels the DSP/haptic loop after `~2.5 s` of silence (`<-58 dBFS`), and event-driven CoreAudio listeners pause immediately for calls, Low Power Mode, built-in speakers, and trackpad clicks/drags.

## Modes

### Trackpad Feel Presets (`VibeEngine`)

| Mode | Signal & Band | Feels like |
|---|---|---|
| **Bass Only** | Sub-bass bed (`62–100 Hz`) + pitch-drop kick (`62–142 Hz`) + Drop-Bloom | Deep 808 weight and clean kick thumps |
| **Rhythm + Bass** | Sub/kick layer + crisp transient snaps (`176–206 Hz`) | Full dual-layer drum pocket |
| **Cinema** | Center-dialog suppression + `< 78 Hz` LFE & impact detection | Calm during casual talking; full punch on explosions, footsteps, and hits |
| **Lyrics** | Wiener Mid/Side + 512-pt Boersma/Comb `f0` + Order-14 LPC `F1+F2` (`≤ 2,320 Hz`), `1.36×` FOF OLA, `≤ 0.48` ceiling | **Velvet Voice** warm, rattle-free vocal articulation with soft `1.65–2.34 kHz` consonants |
| **Full Song** | Deep sub/kick (`62–132 Hz`) + pitch-synchronous `F1 + F2` vocals | Vocals and bass together, switching cleanly to bass + rhythm on instrumentals |
| **Subtle** | Featherweight low-frequency pulse | Gentle background groove for coding, reading, or writing |

### Keyboard Lighting Modes (`VibeLightEngine`)

| Mode | Source | Looks like |
|---|---|---|
| **Music Glow** | Sub-bass + mid-harmonics + Drop-Bloom | Adaptive optical wave riding bass swells up to 100% of Mac brightness |
| **Beat Pulse** | Kick & snare transients | Crisp groove flashes with smooth decay tails |
| **Vocal Glow** | Isolated center vocals & melody | Shimmering brightness following lyrical phrasing |
| **Calm Breath** | Internal `~5.6 s` cosine wave (no audio tap) | Slow meditative breathing glow at near-zero CPU |

### Multi-Finger Draw Textures (`60–215 Hz`, up to 10 fingers)

| Texture | Feel |
|---|---|
| **Regular** | Adaptive pencil grain on slow strokes blending into resonant glides on fast strokes |
| **Micro-Clicks** | Crisp discrete mechanical detent ticks at fixed physical travel intervals |
| **Strings** | 8 virtual vertical bass strings (`65–204 Hz`) that pluck as fingers strum across |
| **Elastic** | Tightening tension ticks as you pull from touch-down, plus a two-pulse snap-back recoil on release |

Also included: **3 live themes** (`Black & White`, `Clear`, `Accent Matching`), **Velvet Fade-In** (`~350 ms` ease-out wake ramp), **Ringtone Vibration Sync**, **4-Finger Tap** pause/resume, **`⌥⇧V`** global hotkey, and **Launch at Login** (`SMAppService`).

## Install from source

Requires **macOS 14.2+** (Sonoma, Sequoia, or newer) and Xcode Command Line Tools (`swiftc`, `lipo`, `iconutil`, `codesign`; `actool` optional for `Assets.car`):

```bash
git clone https://github.com/swaypeak/VibePAD && cd VibePAD
chmod +x build.sh
./build.sh
open build/VibePAD.app
```

Install into `/Applications`:

```bash
cp -R build/VibePAD.app /Applications/
```

## Hardware and compatibility

### Devices & macOS

| Target | Status | Details |
|---|---|---|
| Apple Silicon & Intel Macs (macOS 14.2+) | ✅ | Built as a Universal (`arm64` + `x86_64`) binary for CoreAudio Process Taps |
| MacBook Force Touch Trackpad (2015+) | ✅ | Full `VibeEngine` presets, 4-texture Draw, Mac Haptics, and 4-finger tap |
| Magic Trackpad 2+ | ✅ | Works as an external Force Touch tactile surface |
| MacBook Backlit Keyboard | ✅ | Driven natively via `CoreBrightness.framework` (`KeyboardBrightnessClient`) |
| Mac App Store | ⚠️ | Not distributed via MAS due to private `MultitouchSupport` / `CoreBrightness` frameworks |

### Safety guarantees

| Guard | Limit | Purpose |
|---|---|---|
| **Force Touch ceiling** | `hardMaxLevel ≤ 0.90` (`Lyrics ≤ 0.48`) | Keeps the Taptic Engine well within normal operating limits |
| **Normalized actuation** | Multi-tone amplitudes sum to `1.0`; durations `3.0–40.0 ms` | Prevents driver stalling and keeps clicks crisp |
| **Frequency clamping** | `60–215 Hz` (tactile/Draw/Mac Haptics); `≤ 2,420 Hz` (Velvet Voice) | Silent low-band feel without harsh high-frequency buzz |
| **Zero-wear lighting** | `commit: false` + `≥ 0.008` delta throttle + exact restore | Zero SSD/NVRAM wear; restores brightness & Auto-Brightness on exit/signal |
| **NaN / Inf sanitization** | Every DSP, haptic, and brightness sample checked with `isFinite` | Hardware calls are never fed invalid floating-point values |

## Project structure

| File | Role |
|---|---|
| [`VibePADApp.swift`](VibePADApp.swift) | Menu bar `NSStatusItem`, `PeaceIconAnimator`, dual-engine `VibeController`, First-Time Setup, SwiftUI popover (`Trackpad` & `Keyboard Lighting`), `Mac Haptics` meter, `⌥⇧V` hotkey, `SMAppService`, and `SIGTERM`/`SIGINT` cleanup |
| [`VibeEngine.swift`](VibeEngine.swift) | `MultitouchSupport.framework` bridge, direct-CF actuation, Drop-Bloom, Velvet Voice thread, 4-texture Draw, Live Mic claps, Mac Haptics, and 4-Finger Tap recognizer |
| [`VibeLightEngine.swift`](VibeLightEngine.swift) | `CoreBrightness.framework` (`KeyboardBrightnessClient`) optical engine with Stevens' gamma curve, 4 modes, Keep Soft Base Glow, and brightness restoration |
| [`AudioAnalyzer.swift`](AudioAnalyzer.swift) | Single-pass 100 Hz CoreAudio Process Tap + Live Mic input, `0.5 s` noise calibration, Clap/Drop-Bloom/Cinema/Velvet Voice DSP, and zero-polling Call/Output/Ringtone/App Focus monitors |
| [`VibeUpdater.swift`](VibeUpdater.swift) | On-demand GitHub release checker with `CryptoKit` SHA-256 + `codesign` verification and atomic app swap/relaunch |
| [`Info.plist`](Info.plist) | Background agent (`LSUIElement = true`), audio/mic usage descriptions, minimum macOS `14.2`, version `4.0.0` |
| [`build.sh`](build.sh) | Builds Universal (`arm64` + `x86_64`) `VibePAD.app`, compiles `AppIcon.icns` + `Assets.car` from `image.jpeg`, and ad-hoc signs it |

## Version Milestones

| Version | Milestone | Key Additions | Key Changes | Removals / Replacements |
|---|---|---|---|---|
| **[V1 (`1.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v1.0.0)** | Initial Force Touch Music Surface | Driverless macOS 14.2+ `CATapDescription` capture, 2048-pt `vDSP` FFT, `MultitouchSupport` bridge, 6 presets, Draw mode, 3 themes, Velvet Fade-In, 4-Finger Tap, Auto-Pause (`Call`, `Low Power`, `Headphones Only`), Auto-Sleep, `⌥⇧V` hotkey, Launch at Login | Replaced `nospeaker` speech synthesis with live system audio capture & low-frequency tactile synthesis | Virtual audio driver requirement (no BlackHole / kexts) |
| **[V2 (`2.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v2.0.0)** | Process Isolation, Ringtone Sync & Deep Vocal DSP | **App Focus** (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`), **Ringtone Vibration Sync**, `Micro-Clicks` Draw texture, inline bubble dropdowns | `21.3 ms` phoneme window, Wiener Mid/Side isolation, 512-pt Boersma/Comb `f0`, Order-14 LPC `F1 < F2 < F3`, pitch-synchronous OLA | Global-only audio capture limitation when focusing a single app |
| **[V3 (`3.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v3.0.0)** | Cinema Mode, Velvet Voice, 4 Draw Textures & Mac Haptics | **Cinema** preset (dialog suppression + `< 78 Hz` LFE), `Strings` & `Elastic` silent Draw textures, **Mac Haptics** (`Volume`, `Mute`, `Brightness`, `Space Swipe`, `App Switch`), per-app Feel preset memory | Re-engineered `Lyrics` into rattle-free **Velvet Voice** (`≤ 0.48` ceiling, `F1+F2 ≤ 2,320 Hz`, `24 ms` tongue-slew, `1.36×` FOF OLA); moved Velvet Fade-In & Ringtone Sync into seamless background features | Standalone `Rhythm` preset (merged into `Rhythm + Bass`); harsh `F3` (`≤ 4.2 kHz`) & `2.6–8.2 kHz` sibilance bursts; extra Fade-In / Ringtone UI toggles |
| **[V4 (`4.0.0`, Build 15)](https://github.com/swaypeak/VibePAD/releases/tag/v4.0.0)** | Dual-Engine Tactile + Keyboard Optical Architecture | **`VibeLightEngine`** (`CoreBrightness`, 4 modes, 1:1 `MAC SYNC`, `Keep Soft Base Glow`, full native ALS hand-back, zero-write sleep/wake recovery), **`Trackpad` · `Keyboard Lighting`** switcher, single-pass 100 Hz shared DSP, **Drop-Bloom (`1.18×`)**, **Live Mic + Clap Ripples**, dedicated **Mac Haptics meter & slider** (active in Draw), shared **App Focus**, dual **4-Finger Tap + 4-step cycle**, First-Time Setup, **`VibeUpdater`** SHA-256 self-updater, V4 icon | Renamed `HapticEngine.swift` → `VibeEngine.swift`; direct-CF hot path; Swift 6 strict-concurrency clean (`arm64` + `x86_64`); restored V1 kick punch & weight (`14.0–18.5 ms` pulses, `44 ms` decay, tuned 100 Hz onset deltas) | `HapticEngine.swift`; independent keyboard brightness scaling; trackpad clicks on Keyboard Lighting UI actions; `!isDrawMode` block on Mac Haptics; idle/wake `CoreBrightness` writes |

For the full version-by-version breakdown, see [`V1_TO_V4_RELEASE_NOTES.md`](V1_TO_V4_RELEASE_NOTES.md).

## Credits

Started from [`os6/nospeaker`](https://github.com/os6/nospeaker)'s `MultitouchSupport.framework` haptic bridge (by **os6** & **shiwang**), and evolved into SwayPeak's dual-engine CoreAudio/vDSP tactile and `CoreBrightness` optical architecture.

## License and attribution

| What | License | What it requires |
|---|---|---|
| VibePAD source & releases | [MIT License](LICENSE) (`Copyright (c) 2026 SwayPeak`) | Keep the copyright and permission notice in copies or substantial portions of the Software |
| Adapted `MultitouchSupport` bridge | [MIT License](LICENSE) (`Copyright (c) 2026 Cody Collier`, [`os6/nospeaker`](https://github.com/os6/nospeaker)) | Keep the upstream copyright and permission notice alongside VibePAD's |

© 2026 SwayPeak. Not affiliated with Apple. MacBook, Force Touch, and CoreAudio are trademarks of Apple Inc.
