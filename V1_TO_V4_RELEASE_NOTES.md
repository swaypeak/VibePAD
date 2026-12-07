# VibePAD — Complete Evolution & Release Notes (`V1.0.0` → `V4.0.0`, Build 15)

> **Purpose:** Reference changelog and release handoff note for **SwayPeak** and the **GitHub Uploader Agent**, covering every addition, architectural change, refinement, and removal across `V1` → `V2` → `V3` → `V4`.

---

## 1. Quick Summary Matrix (`V1` → `V4`)

| Version | Milestone | Key Addons | Key Changes / Refactors | Key Removals / Replacements |
|---|---|---|---|---|
| **V1 (`1.0.0`)** | Initial Force Touch Music Surface | CoreAudio Process Tap (`CATapDescription`), 2048-pt `vDSP` FFT, `HapticEngine` (`MultitouchSupport`), 6 presets (`Bass Only`, `Rhythm`, `Rhythm + Bass`, `Lyrics`, `Full Song`, `Subtle`), Draw mode, 3 themes, Velvet Fade-In, 4-Finger Tap, Auto-Pause (`Call`, `Low Power`, `Headphones Only`), Auto-Sleep, `⌥⇧V` hotkey, `SMAppService` Launch at Login | Replaced upstream `nospeaker` speech synthesis with live driverless macOS 14.2+ audio capture & low-frequency tactile synthesis | Virtual audio driver requirement (no BlackHole / kexts needed) |
| **V2 (`2.0.0`)** | Process Isolation, Ringtone Sync & Deep Vocal DSP | **App Focus** (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`), **Ringtone Vibration Sync** (`RingtoneMonitor`), **2nd Draw Texture** (`Micro-Clicks`), Apple-style inline bubble dropdowns | Upgraded `Lyrics` & `Full Song` to `21.3 ms` phoneme window, Wiener Mid/Side isolation, 512-pt Boersma/Comb `f0`, Order-14 LPC `F1 < F2 < F3`, pitch-synchronous OLA | Global-only audio capture limitation when focusing a single media app |
| **V3 (`3.0.0`)** | Cinema Mode, Velvet Voice, 4 Draw Textures & Mac Haptics | **Cinema** preset (dialog suppression + `< 78 Hz` LFE), **Strings** & **Elastic** silent Draw textures (4 total), **Mac Haptics** (`Volume`, `Mute`, `Brightness`, `Space Swipe`, `App Switch`), per-app Feel preset memory | Re-engineered `Lyrics` into rattle-free **Velvet Voice** (`≤ 0.48` ceiling, `F1+F2 ≤ 2,320 Hz`, `24 ms` tongue-slew, `1.36×` FOF OLA); made Velvet Fade-In & Ringtone Sync seamless background features | Standalone **`Rhythm`** preset (merged into `Rhythm + Bass` to make room for `Cinema`); harsh `F3` (`≤ 4.2 kHz`) & `2.6–8.2 kHz` sibilance bursts; extra menu toggles for Fade-In / Ringtone Sync |
| **V4 (`4.0.0`, Build 15)** | Dual-Engine Tactile + Keyboard Optical Architecture | **`VibeLightEngine`** (`CoreBrightness` keyboard backlight, 4 modes, 1:1 `MAC SYNC` slider, `Keep Soft Base Glow`, full native macOS ALS hand-back, zero-write sleep/wake recovery), **`Trackpad` · `Keyboard Lighting`** section switcher, **Single-Pass 100 Hz Shared DSP**, **Drop-Bloom (`1.18×`)**, **Live Mic + Clap Ripples**, dedicated **Mac Haptics 14-bar meter & slider** (active even during Draw), **Shared App Focus** across both engines, **Dual 4-Finger Tap toggles + 4-step cycle**, **First-Time-Only Setup** (`I'll learn it myself` skip), **`VibeUpdater`** SHA-256 self-updater, new monochrome **V4 App Icon** | Renamed `HapticEngine.swift` → **`VibeEngine.swift`**; direct-CF hot-path actuation; Swift 6 `-strict-concurrency=complete -warnings-as-errors` clean across `arm64` + `x86_64`; shortened credits footer (`V4 · Created by SwayPeak · Built off nospeaker`) | **`HapticEngine.swift`** (replaced by `VibeEngine.swift`); independent/unconjoined keyboard brightness scaling; trackpad confirmation clicks on Keyboard Lighting UI actions; `!isDrawMode` block on Mac Haptics; gratuitous `CoreBrightness` `commit: false` writes on display sleep/wake |

---

## 2. Detailed Version-by-Version Breakdown

### V1 (`v1.0.0`) — Tactile Trackpad Foundation
- **Added:**
  - Driverless system audio capture on macOS 14.2+ via CoreAudio Process Taps (`CATapDescription`).
  - Zero-allocation stereo Mid/Side ring buffer and `Accelerate`/`vDSP` 2048-point FFT analyzer (`AudioAnalyzer.swift`).
  - Dynamic `MultitouchSupport.framework` (`MTActuator*`) Force Touch bridge (`HapticEngine.swift`) with `hardMaxLevel ≤ 0.90` and normalized multi-tone waveforms (`60–215 Hz` tactile band; `≤ 1,400 Hz` early vocal formants).
  - **6 Feel Presets:** `Bass Only`, `Rhythm`, `Rhythm + Bass`, `Lyrics`, `Full Song`, `Subtle`.
  - **Multi-Finger Draw Mode:** Up to 10 simultaneous fingers with velocity-sensitive grain-to-glide response.
  - **UI & Automation:** Animated peace-sign menu bar template icon (`PeaceIconAnimator`), 3 live themes (`Black & White`, `Clear`, `Accent Matching`), perceptual intensity curve (`u^0.66`), Velvet Fade-In (`~350 ms`), 4-Finger Tap pause/resume, event-driven auto-pause (`On a Call`, `Low Power Mode`, `Headphones Only`), Auto-Sleep on Silence (`~2.5 s` below `-58 dBFS`), click/drag auto-ducking, `⌥⇧V` Carbon global hotkey, and `SMAppService.mainApp` Launch at Login.

---

### V2 (`v2.0.0`) — App Focus, Ringtone Sync & Articulatory Vocal Tracking
- **Added:**
  - **App Focus (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`):** Per-process `CATapDescription(stereoMixdownOfProcesses:)` isolating the selected media app, blocking system notification chimes, and tearing down the tap for `0%` CPU when paused.
  - **Ringtone Vibration Sync (`RingtoneMonitor`):** Event-driven CoreAudio process listener (`kAudioHardwarePropertyProcessObjectList`) detecting incoming calls across FaceTime, iPhone Continuity, Zoom, Discord, WhatsApp, Teams, and Slack, vibrating 1:1 with the ringtone.
  - **Draw Textures (2 Modes):** Added `Micro-Clicks` (discrete physical-travel detent ticks) alongside `Regular` in an inline Apple-style bubble selector.
- **Changed:**
  - **Deep Vocal DSP (`Lyrics` & `Full Song`):** Introduced `21.3 ms` (1024-pt) phoneme analysis window, Wiener stereo Mid/Side center isolation, 512-pt Boersma Hann-normalized autocorrelation + harmonic-minus-valley comb `f0` pitch tracker, 12 kHz Order-14 LPC + Harmonic-Comb ordered formants (`F1 < F2 < F3`), 3-frame onset-reset median filtering, and pitch-synchronous glottal overlap-add.

---

### V3 (`v3.0.0`) — Cinema Mode, Velvet Voice, 4 Silent Draw Textures & Mac Haptics
- **Added:**
  - **`Cinema` Preset:** Active center-dialog suppression keeping casual movie/YouTube speech calm while `< 78 Hz` LFE swells, footsteps, punches, and explosions hit with full contrast.
  - **2 New Silent Draw Textures (`60–215 Hz`, 4 Total):**
    - `Strings`: 8 virtual vertical bass strings (`65–204 Hz`) that pluck as fingers strum across the pad.
    - `Elastic`: Progressive pull-tension ticks (`76–200 Hz`) from touch-down anchor plus a two-pulse snap-back recoil on finger lift.
  - **Mac Haptics (`MacHapticsMonitor`):** Zero-polling, zero-permission system micro-haptics for Volume/Mute (pitch-climbing ticks + 0%/100% boundary thump), Display Brightness (`DisplayServices` notifications with Auto-Brightness drift filtering), Desktop Space swipes, and App switches.
  - **Per-App Preset Memory:** App Focus remembers your chosen Feel preset per focused app.
- **Changed:**
  - **Velvet Voice (`Lyrics`):** Softened vocal ceiling to `≤ 0.48`, capped `F1 + F2 ≤ 2,320 Hz`, added `24 ms` articulatory tongue-slew glides, `1.36×` Gaussian FOF overlap-add, warm chest fundamental body, and feather-soft `1.65–2.35 kHz` airy consonants (`≤ 0.15`).
  - Converted Velvet Fade-In and Ringtone Sync into built-in automatic behaviors.
- **Removed / Replaced:**
  - Removed standalone **`Rhythm`** preset (consolidated into **`Rhythm + Bass`** so **`Cinema`** fits cleanly into the 2×3 preset grid).
  - Removed high-frequency `F3` (`≤ 4,200 Hz`) and `2.6–8.2 kHz` sibilance bursts from `Lyrics` to eliminate any harsh high-frequency trackpad buzz/rattle.
  - Removed separate UI toggle rows for Velvet Fade-In and Ringtone Sync to keep the popover compact.

---

### V4 (`v4.0.0`, Build 15 — Definitive Dual-Engine Release)

#### What Was Added in V4
1. **`VibeLightEngine.swift` — Native MacBook Keyboard Backlight Engine (`CoreBrightness.framework`):**
   - **1:1 Conjoined `MAC SYNC` Brightness Slider:** Dynamically bridges `KeyboardBrightnessClient` (`setBrightness:forKeyboard:` + `KeyboardBacklightBrightness` observer) so VibePAD's brightness slider, macOS Control Center, System Settings, and F5/F6 brightness keys move 1:1 together (`100%` = true maximum hardware nits).
   - **Adaptive Full-Range Optical Normalizer:** Rolling peak tracker + `1.38` perceptual gamma curve so every song dynamically reaches 100% of your chosen Mac brightness without clipping or strobing.
   - **4 Keyboard Lighting Modes:**
     - `Music Glow` — Warm sub-bass + mid-harmonics + Drop-Bloom wave.
     - `Beat Pulse` — Crisp kick & snare transient flashes with smooth decay.
     - `Vocal Glow` — Center-isolated vocal & melody shimmer.
     - `Calm Breath` — Meditative `5.6 s` cosine wave at 30 Hz with **zero audio capture**.
   - **Active-Only `Keep Soft Base Glow` (`24%`):** Maintains a readable `24%` floor during active modulation (`0%` dark-to-bright contrast when toggled off), while always settling cleanly back to your Mac's native brightness when silent.
   - **True Native macOS Ambient Light Sensor (ALS) Hand-Back:** Serialized via `hardwareLock` (`NSLock`) + synchronous XPC barrier + `BrightnessSystemClient` (`KeyboardBacklightABSuspend = false` verified via readback) + `suspendIdleDimming(false)` + immediate live ALS lux re-evaluation (`enableAutoBrightness` cycle when Auto-Brightness is enabled), preserving `KeyboardBacklightCurve` 100% intact.
   - **Zero-Write Display & Clamshell Sleep/Wake Protection (Builds 12–14):** Ignores sleep-induced `0.0` brightness shutoffs so user brightness is never clobbered to `0%`, releases ownership cleanly before sleep, and sends **zero** `CoreBrightness` XPC writes during display/system wake (preventing races ahead of `corebrightnessd`'s `User activity 1` Idle-Dim wake event), followed by a read-only sync 450 ms post-wake.
2. **Unified Dual-Section Popover (`Trackpad` · `Keyboard Lighting`):**
   - Segmented switcher inside one compact menu bar popover controlling both engines independently or together.
3. **Single-Pass Shared 100 Hz DSP (`AudioAnalyzer.swift`):**
   - One `Accelerate`/`vDSP` pass feeds both `VibeEngine` and `VibeLightEngine` simultaneously (`~0.50–0.58%` combined CPU when active; `0.0%` CPU when silent/sleeping).
4. **Drop-Bloom Detector (`1.18×`):**
   - Rolling `~2.5 s` energy-contrast detector triggers a synchronized `1.18×` bloom across Force Touch haptics and keyboard backlight on musical drops.
5. **Live Mic Input + Clap / Tap-Beat Ripples:**
   - Low-latency CoreAudio microphone input (available in both sections) with automatic default-input rebinding (AirPods / external mics), `0.50 s` room noise-floor calibration, and broadband clap/tap-beat transient ripples across trackpad + keyboard.
6. **Independent `Mac Haptics` Slider & 14-Bar Live Pulse Meter (Active in Draw Mode):**
   - Dedicated intensity curve and live 14-bar telemetry meter with event badges (`VOL`, `MUTE`, `BRIGHT`, `SPACE`, `APP`), kept **enabled even while Draw Mode is active** (Build 14).
7. **Linked `App Focus` Across Both `Trackpad` & `Keyboard Lighting` (Build 10):**
   - Shared `AppFocusRow` in both tabs; prevents global system audio from leaking random sounds onto the trackpad when Keyboard Lighting is active while waiting for a focused app.
8. **Dual `4-Finger Tap to Pause/Resume` Toggles + 4-Step Cycle (Build 11):**
   - Toggle present in both `Trackpad` and `Keyboard Lighting` sections:
     - **Both toggles ON** → 4-step cycle: **1st tap** enables Trackpad → **2nd tap** enables Keyboard Lighting → **3rd tap** turns off Trackpad → **4th tap** turns off Keyboard Lighting.
     - **Only one toggle ON** → toggles only that section.
9. **First-Time-Only Interactive Setup (`vibepad.v4.firstTimeSetupDone`):**
   - Appears strictly on first setup only, with live tactile + keyboard glow previews and a top-right **`I'll learn it myself`** quick-skip button.
10. **`VibeUpdater.swift` — Verified One-Click Self-Updater:**
    - Zero background network calls; queries `api.github.com/repos/swaypeak/VibePAD/releases/latest` only when clicked, validates SemVer + GitHub host allowlist, verifies `CryptoKit` SHA-256 against `SHA256SUMS.txt` and `codesign --verify --deep --strict`, atomically swaps `VibePAD.app`, and relaunches.
11. **New V4 App Icon & Brand Assets:**
    - Monochrome squircle icon featuring a MacBook keyboard, Force Touch trackpad, and floating musical notes (`image.jpeg` → `AppIcon.icns` + `Assets.car`, plus `docs/brand/icon.png`).

#### What Was Changed / Refactored in V4
- **`HapticEngine.swift` → `VibeEngine.swift`:** Renamed class and file to `VibeEngine`, optimized hot-path actuation with direct CoreFoundation dictionaries, and enforced finite/clamp sanitization (`vibeSanitizeFloat` / `vibeSanitizeDouble`) across every DSP, haptic, and lighting boundary.
- **Swift 6 Strict Concurrency:** Entire codebase (`VibeEngine.swift`, `VibeLightEngine.swift`, `AudioAnalyzer.swift`, `VibeUpdater.swift`, `VibePADApp.swift`) compiles with **0 warnings and 0 errors** under `-swift-version 6 -strict-concurrency=complete -warnings-as-errors` for both `arm64-apple-macos14.2` and `x86_64-apple-macos14.2`.
- **Concise Credits Footer:** Updated bottom-left footer to **`V4 · Created by SwayPeak · Built off nospeaker`**, with full `os6` & `shiwang` upstream attribution and V1→V4 engine architecture details inside the expandable `About` card and `LICENSE`.
- **`Info.plist`:** Added `NSMicrophoneUsageDescription` for optional Live Mic mode; set `CFBundleShortVersionString = 4.0.0`, `CFBundleVersion = 15`.
- **V1 Kick Punch & Weight Restored (Build 15):** Tuned `VibeEngine` pulse durations (`14.0–18.5 ms`), restored `0.90` ceiling on `Bass Only` / `Rhythm + Bass` (`0.86` on `Full Song`), restored `44 ms` kick decay + full pitch-drop phase reset, and scaled `AudioAnalyzer` `kickDelta`/`rhythmDelta` onset thresholds (`0.088`/`0.082`) for the 100 Hz (`10 ms`) step — zero extra CPU, RAM, or battery overhead, strictly within all hardware safety invariants (`<= 0.90`, `Lyrics <= 0.48`).

#### What Was Removed in V4
- **Removed `HapticEngine.swift`:** Superseded by `VibeEngine.swift`.
- **Removed Independent Keyboard Brightness Scaling:** Replaced with 1:1 conjoined `MAC SYNC` hardware brightness control so VibePAD never desynchronizes from macOS's native brightness meter.
- **Removed Trackpad Haptic Clicks on Keyboard Lighting Controls (Build 10):** Toggling Keyboard Lighting or switching lighting modes no longer fires clicks on the trackpad.
- **Removed `!self.isDrawMode` Gate on Mac Haptics (Build 14):** Mac Haptics now remains active while Draw Mode is on.
- **Removed Idle/Wake `CoreBrightness` `commit: false` Writes (Builds 12–13):** Eliminated post-sleep/display-wake writes that previously prevented macOS from waking the keyboard backlight out of Idle Dim.

---

## 3. Handoff Notes for the GitHub Uploader Agent

### Repository & Target Release
- **Repository:** `https://github.com/swaypeak/VibePAD` (`main` branch)
- **Version / Tag:** `v4.0.0` (`CFBundleShortVersionString = 4.0.0`, `CFBundleVersion = 15`)

### Strict Workspace Rules
1. **DO NOT modify or delete `V1/`, `V2/`, or `V3/`** — historical release bundles must remain untouched.
2. **DO NOT commit `build/` or `.DS_Store`** (already ignored via `.gitignore`).
3. **Source files to commit on `main`:**
   - `Info.plist` (bumped to build `15`)
   - `VibeEngine.swift` (V1 kick punch/weight restored at 100 Hz within all `<= 0.90` safety limits)
   - `AudioAnalyzer.swift` (100 Hz-scaled `kickDelta`/`rhythmDelta` onset thresholds)
   - `VibeLightEngine.swift` (sleep/display-wake zero-write fix & idle settle guard)
   - `VibePADApp.swift` (sleep/wake hooks + Mac Haptics kept enabled during Draw mode)
   - `V1_TO_V4_RELEASE_NOTES.md` (this release evolution note)

### Ready-to-Upload `V4/` Release Assets (Universal `arm64` + `x86_64`, Verified)
Located in `/Users/sahib/Desktop/VibePAD/V4/`:
- `V4/VibePAD-v4.0.0.dmg`
  - **SHA-256:** `2812b3367636ac4809feffedbbdfc110a6de932ae37a0bf322e25f6a10218d19`
- `V4/VibePAD-v4.0.0.zip`
  - **SHA-256:** `9b8954f707fc456e7aba1c19d4600b120224e57b93d8da61e07ac10be203fac8`
- `V4/SHA256SUMS.txt` (matches both archives; `VibeUpdater` verifies updates directly against this file!)

### Recommended Upload Commands
```bash
cd /Users/sahib/Desktop/VibePAD

# 1. Verify checksums & signature before publishing
(cd V4 && shasum -a 256 -c SHA256SUMS.txt)
codesign --verify --deep --strict V4/VibePAD.app

# 2. Stage and commit final V4 (build 15) source + release notes
git add Info.plist VibeEngine.swift AudioAnalyzer.swift VibeLightEngine.swift VibePADApp.swift V1_TO_V4_RELEASE_NOTES.md
git commit -m "Finalize VibePAD v4.0.0 (build 15): V1 kick punch, display sleep/wake fix, Mac Haptics in Draw & V1-V4 notes"
git push origin main

# 3. Update v4.0.0 tag & upload updated DMG, ZIP, and SHA256SUMS.txt to GitHub Release
git tag -f v4.0.0
git push origin -f v4.0.0
gh release upload v4.0.0 V4/VibePAD-v4.0.0.dmg V4/VibePAD-v4.0.0.zip V4/SHA256SUMS.txt --clobber
```
