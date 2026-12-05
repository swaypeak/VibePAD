# VibePAD

**Acoustics you can feel.**

VibePAD is an ultra-lightweight, native macOS menu bar app written in pure Swift with **zero third-party dependencies**. It turns your MacBook's Force Touch trackpad (or Magic Trackpad 2+) into a physical tactile surface that pulses with your music's bass, beat, and vocal cadence—without needing virtual audio drivers like BlackHole and without interfering with normal clicking and dragging.

Built off [`os6/nospeaker`](https://github.com/os6/nospeaker)'s `MultitouchSupport.framework` haptic bridge (by `os6` & `shiwang`), VibePAD replaces speech synthesis with live system audio capture, `Accelerate`/`vDSP` DSP, and sculpted low-frequency tactile synthesis.

---

## Features

### 6 Musical & Cinematic Feel Presets
- **Bass Only** — Deep sub-bass bed (`62–100 Hz`) paired with a pitch-dropping kick thump (`62–142 Hz`).
- **Rhythm + Bass** — Dual-layer tactile groove separating deep 808/kick weight and crisp rhythmic snaps (`176–206 Hz`) simultaneously.
- **Cinema** — IMAX / DualSense mode with active center-dialog suppression so casual movie or YouTube talking stays serene while `< 78 Hz` LFE swells, footsteps, punches, and explosions hit with full dynamic contrast.
- **Lyrics** — V3 **Velvet Voice** soft vocal articulation (built off `nospeaker`). Uses a `21.3 ms` phoneme window, Wiener stereo Mid/Side isolation, 512-pt Boersma/Comb pitch tracking, 12 kHz Order-14 LPC + Harmonic-Comb ordered `F1 + F2` formants capped cleanly at `≤ 2,320 Hz`, per-pulse `24 ms` articulatory tongue-slew glides, `1.36×` Gaussian FOF overlap-add, a rattle-free linear ceiling (`≤ 0.48`), warm chest fundamental body, and feather-soft `1.65–2.35 kHz` airy consonants (`≤ 0.15`).
- **Full Song** — Weaves deep sub-bass/kick punch (`62–132 Hz`) right alongside warm `F1 + F2` vocals, transitioning seamlessly to punchy bass+rhythm during instrumental breaks.
- **Subtle** — Featherweight background pulse designed for focus, coding, or writing.

### Multi-Finger Silent **Draw** Mode (4 Textures) & **App Focus**
- **Draw** toggle with a compact Apple-style bubble dropdown (`Regular`, `Micro-Clicks`, `Strings`, `Elastic`), strictly within the `60–215 Hz` silent tactile band and tracking up to 10 simultaneous fingers:
  - **Regular** — Full V1 multi-finger draw feel: adaptive pencil grain on slow strokes blending into lush resonant glides on fast strokes.
  - **Micro-Clicks** — Crisp discrete mechanical detent ticks triggered at fixed physical travel intervals.
  - **Strings** — 8 virtual vertical silent bass strings (`65–204 Hz`) that pluck crisply as fingers strum across them.
  - **Elastic** — Pull away from your touch-down anchor for tightening tension ticks (`76–200 Hz`) and a two-pulse snap-back recoil on release.
- **App Focus** toggle with a compact Apple-style bubble dropdown (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`) powered by event-driven CoreAudio process taps (`CATapDescription(stereoMixdownOfProcesses:)`):
  - Isolates only the chosen player (blocking notification chimes, alerts, and other apps), remembers your preferred Feel preset automatically per app, and completely tears down the audio tap for **0% CPU** whenever that app isn't playing.

### Tactile Polish, Mac Haptics, Themes & Smart Automation
- **Mac Haptics** — Zero-polling, zero-permission tactile clicks on Volume/Mute (native CoreAudio output device listeners with pitch climb & 0%/100% end-stop bump), Brightness (`DisplayServices` native notifications with Auto-Brightness drift filtering), Desktop Space swipes (`activeSpaceDidChangeNotification`), and App Switching (`didActivateApplicationNotification`).
- **Built-In Velvet Fade-In & Ringtone Sync** — Smooth ~350 ms ease-out gain ramp on playback start and event-driven incoming call ringtone sync running cleanly in the background with zero menu clutter.
- **Animated Peace-Sign Menu Bar Icon** — Template vector icon adapting automatically to light/dark menu bars, driven by a coupled harmonic micro-oscillation when active and zero timers/redraws when idle or paused.
- **3 Live Themes (`@AppStorage`)** — Switch instantly via 3 small circular swatches:
  1. **Black & White** — Obsidian `#000000` background, white typography, monochrome controls.
  2. **Clear** — Neutral cloudy frosted glass (`NSVisualEffectView`) with zero blue tint.
  3. **Accent Matching** — Adapts highlights to your macOS system accent color with automatic contrast ink.
- **Perceptual Low-Intensity Response** — Non-linear concave psychophysical curve (`u^0.66`), dead-zone compensation, and low-intensity transient sharpening keep kicks crisp even between 15% and 45%.
- **4-Finger Tap to Pause/Resume** — Optional zero-allocation `MultitouchSupport` gesture recognizer to toggle VibePAD anywhere on the trackpad (rejects swipes/drags and clicks).
- **Event-Driven Auto-Pause (Zero Polling):**
  - **On a Call** — CoreAudio listener (`kAudioDevicePropertyDeviceIsRunningSomewhere`) on the default mic catches FaceTime, Zoom, Discord, Meet, Slack, etc.
  - **Low Power Mode** — Observes `NSProcessInfoPowerStateDidChange`.
  - **Headphones Only** — CoreAudio output route listener (`kAudioHardwarePropertyDefaultOutputDevice` / `kAudioDevicePropertyTransportType` / `kAudioDevicePropertyDataSource`) pauses automatically when using built-in speakers.
- **Auto-Sleep on Silence** — Cancels the DSP/haptic loop completely after ~2.5 s of silence (`<-58 dBFS`) and wakes instantaneously when playback resumes.
- **Auto-Duck on Click / Drag** — Pauses haptics for ~260–300 ms during normal clicks, drags, and Force Touch presses so trackpad clicks stay crisp.
- **Global Hotkey & Launch at Login** — Toggle anytime with `⌥⇧V` (Carbon `RegisterEventHotKey`, no Accessibility permission needed) and optional `SMAppService.mainApp` login item.

---

## Hardware Safety Guarantees

- **Hard Ceiling:** `hardMaxLevel` is strictly capped at `0.90` (`Lyrics` capped softly at `≤ 0.48` for rattle-free warm vocals) so the Force Touch Taptic Engine is never overdriven.
- **Normalized Tones:** All multi-tone actuation dictionaries normalize amplitudes to sum to `1.0` (preventing driver stalling) and clamp durations safely to `3.0–40 ms`.
- **Safe Frequency Windows:** Bass, rhythm+bass, cinema, subtle, draw (all 4 textures), mac haptics, and ringtone modes are strictly clamped to `60–215 Hz`; Velvet Voice vocal formant modes (`Lyrics` and `Full Song`) are warmly capped at `≤ 2,420 Hz`.
- **Clean Teardown:** Properly closes `MTActuatorClose` and stops audio taps on sleep/quit.

---

## Project Structure

- [`VibePADApp.swift`](VibePADApp.swift) — Menu bar `NSStatusItem` + `PeaceIconAnimator`, `VibeController` state machine, theme system, SwiftUI popover UI, `⌥⇧V` global hotkey, `SMAppService` launch at login, and inline About card.
- [`AudioAnalyzer.swift`](AudioAnalyzer.swift) — Stereo macOS 14.2+ Core Audio Process Tap capture, zero-allocation Mid/Side ring buffer, `Accelerate`/`vDSP` 2048-point FFT, bass/beat onset & F1/F2 vocal formant DSP, `CallActivityMonitor`, and `OutputRouteMonitor`.
- [`HapticEngine.swift`](HapticEngine.swift) — Dynamic `MultitouchSupport.framework` bridge, perceptual intensity curve, Velvet Fade-In, preset synthesis, click/drag auto-ducking, Multi-Finger Draw engine, and 4-Finger Tap recognizer.
- [`Info.plist`](Info.plist) — Background app (`LSUIElement = true`), `NSAudioCaptureUsageDescription`, minimum macOS `14.2`, icon metadata.
- [`build.sh`](build.sh) — Builds a Universal (`arm64` + `x86_64`) standalone `VibePAD.app` bundle, compiles `AppIcon.icns` + `Assets.car` from `image.jpeg`, and ad-hoc signs it.
- [`image.jpeg`](image.jpeg) — Source artwork for the VibePAD app icon.

---

## Requirements & Building

- **macOS 14.2+** (Sonoma, Sequoia, or newer) for driverless Core Audio Process Taps
- **Force Touch trackpad** (MacBook 2015+ or Magic Trackpad 2+)
- **Xcode / Swift toolchain** (`swiftc`, `lipo`, `iconutil`, `codesign`; `actool` optional for `Assets.car`)

```bash
chmod +x build.sh
./build.sh
open build/VibePAD.app
```

To install into `/Applications`:

```bash
cp -R build/VibePAD.app /Applications/
```

On first launch, allow **System Audio Recording Only** when prompted by macOS so VibePAD can analyze playing media locally. No audio is ever recorded or sent anywhere.

---

## Credits

Created by **SwayPeak** · Built off [`nospeaker`](https://github.com/os6/nospeaker) by **os6** and **shiwang** (MIT License).
