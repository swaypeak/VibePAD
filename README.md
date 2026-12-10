<div align="center">
  <img src="docs/brand/icon.png" width="128" height="128" alt="VibePAD icon">

  <h1><b>VibePAD</b></h1>

  <p>
    <b>Acoustics you can feel.</b><br>
    Bring your MacBook to life — feel every bassline through your Force Touch trackpad<br>
    and watch your backlit keyboard glow in real time with your music.
  </p>

  <p>
    <a href="https://github.com/swaypeak/VibePAD/releases/latest/download/VibePAD-v4.0.0.dmg">
      <img alt="Download VibePAD for macOS" src="https://img.shields.io/badge/%E2%AC%87%20Download%20for%20macOS-VibePAD%20v4.0.0%20(.dmg)-0a84ff?style=for-the-badge&logo=apple&logoColor=white">
    </a>
  </p>

  <p>
    <i>~ Free &amp; open-source · macOS 14.2+ · Apple Silicon &amp; Intel · Zero virtual audio drivers ~</i>
  </p>

  <p>
    <img alt="macOS 14.2+" src="https://img.shields.io/badge/macOS-14.2%2B-1d1d1f?style=flat-square&logo=apple&logoColor=white">
    <img alt="Universal Binary" src="https://img.shields.io/badge/Universal-arm64%20%7C%20x86__64-0a84ff?style=flat-square">
    <img alt="Pure Native Swift" src="https://img.shields.io/badge/Swift-zero%20dependencies-34c759?style=flat-square&logo=swift&logoColor=white">
    <a href="https://github.com/swaypeak/VibePAD/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/swaypeak/VibePAD/total?style=flat-square&color=bf5af2&label=downloads"></a>
    <a href="#license-and-attribution"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-ff9f0a?style=flat-square"></a>
  </p>

  <p>
    <a href="#getting-started">Getting Started</a> ·
    <a href="#why-youll-love-it">Highlights</a> ·
    <a href="#modes--presets">Modes &amp; Presets</a> ·
    <a href="#how-it-works">How It Works</a> ·
    <a href="#compatibility--safety">Compatibility &amp; Safety</a> ·
    <a href="#faq">FAQ</a> ·
    <a href="#version-milestones">Version Milestones</a> ·
    <a href="#license-and-attribution">License</a>
  </p>
</div>

---

Ever wished you could *feel* the kick drum of your favorite track right under your fingertips, or see your MacBook's keyboard softly pulse when the chorus drops?

**VibePAD** sits quietly in your macOS menu bar and turns your MacBook's **Force Touch trackpad** and **keyboard backlight** into expressive, music-synced surfaces. It's written in 100% pure native Swift with **zero third-party dependencies** — meaning no virtual audio drivers like BlackHole to install, no extra windows cluttering your Dock, and normal clicking and dragging always stay crisp.

> [!TIP]
> **100% Private & Local:** VibePAD analyzes playing audio right in memory using macOS's built-in CoreAudio tap. **Nothing is ever recorded, saved, or sent anywhere**, and VibePAD makes zero background network calls unless you click the corner update button yourself.

---

## Getting Started

### 1. Download & Install (Recommended)

1. Grab **[`VibePAD-v4.0.0.dmg`](https://github.com/swaypeak/VibePAD/releases/latest/download/VibePAD-v4.0.0.dmg)** (or [`VibePAD-v4.0.0.zip`](https://github.com/swaypeak/VibePAD/releases/latest)) from the [Latest Release](https://github.com/swaypeak/VibePAD/releases/latest).
2. Open the disk image and drag **VibePAD.app** into your **`/Applications`** folder.
3. Launch **VibePAD** — look for the animated peace-sign icon in your top menu bar!

On your very first launch, a friendly **First-Time Setup** card walks you through macOS's local **System Audio Recording Only** permission and lets you preview both engines right away (or click **I'll learn it myself** in the corner to jump straight in).

> [!IMPORTANT]
> **Seeing an "unidentified developer" warning on first open?**
> Because VibePAD is free, open-source, and ad-hoc signed rather than notarized with a paid Apple Developer account, macOS Gatekeeper may ask you to confirm the first launch. You only need to do this once:
>
> - **Quickest fix (Terminal):**
>   ```bash
>   xattr -cr /Applications/VibePAD.app
>   ```
> - **Or without Terminal:** Right-click **VibePAD.app** in `/Applications` → click **Open** (or allow it under **System Settings → Privacy & Security → Open Anyway**).

### 2. Or Build From Source

Requires **macOS 14.2+** (Sonoma, Sequoia, or newer) and Xcode Command Line Tools (`swiftc`, `lipo`, `iconutil`, `codesign`; `actool` optional for `Assets.car`):

```bash
git clone https://github.com/swaypeak/VibePAD && cd VibePAD
chmod +x build.sh
./build.sh
open build/VibePAD.app
```

To copy your freshly built app into `/Applications`:

```bash
cp -R build/VibePAD.app /Applications/
```

---

## Why You'll Love It

### Two Surfaces, One Featherlight Engine
- **Unified Menu Bar Popover (`Trackpad` · `Keyboard Lighting`):** Flip effortlessly between Force Touch haptics and keyboard lighting inside one compact popover. Run them together in lockstep or run either one solo.
- **Barely Touches Your Battery:** Both engines share **one single 100 Hz `Accelerate`/`vDSP` pass** (~`0.50%` combined CPU while music is playing), and drop automatically to **`0.0%` CPU** after `~2.5 s` of silence.

### Native Mac Keyboard Lighting Sync (`CoreBrightness`)
- **1:1 `MAC SYNC` Brightness:** VibePAD's `BRIGHTNESS` slider stays synchronized in both directions with macOS Control Center and your hardware brightness keys (`100%` = true max brilliance).
- **Respects Ambient Light & Sleep:** Leaves macOS's native **Adjust keyboard brightness in low light** sensor 100% intact, uses zero-wear `commit: false` hardware fades, and restores your exact brightness whenever you pause, turn off, close the lid, or quit (`SIGTERM`/`SIGINT`).

### Smart Everyday Touches
- **App Focus & Per-App Memory:** Lock VibePAD onto `Apple Music`, `Spotify`, `YouTube`, or `Playing Now`. It blocks random notification chimes, remembers your favorite Feel preset for each app, and tears down the audio tap for `0%` CPU whenever that app pauses.
- **Drop-Bloom (`1.18×`):** A rolling `~2.5 s` energy-contrast detector senses quiet bridges followed by heavy drops — swelling both your trackpad and keyboard backlight together when the beat hits.
- **Live Mic & Clap Ripples:** Sync to vinyl, room speakers, your own voice, or claps! Automatically calibrates to your room's noise floor in `0.5 s`, rebinds seamlessly when AirPods or mics switch, and sends synchronized ripples across trackpad + keys when you clap or tap a beat.
- **Mac Haptics:** Subtle, zero-permission tactile clicks for **Volume**, **Mute**, **Display Brightness**, **Desktop Space swipes**, and **App switching** — complete with its own independent intensity slider and live 14-bar response meter (even active while in Draw mode).
- **Life-Friendly Automation:**
  - **3 Live Themes:** Instant circular swatches for **Black & White**, **Clear** (frosted glass), and **Accent Matching**.
  - **Zero-Polling Auto-Pause:** Automatically steps aside when you're **On a Call**, in **Low Power Mode**, on **Built-in Speakers** (optional Headphones-Only mode), or **Clicking & Dragging** on the trackpad.
  - **Quick Controls:** Toggle anytime with **`⌥⇧V`**, use **4-Finger Tap** on the trackpad (supports individual toggles or a 4-step cycle across both engines), enjoy **Velvet Fade-In** (`~350 ms` gentle wake), **Ringtone Vibration Sync** on incoming calls, **Launch at Login** (`SMAppService`), and a **One-Click Self-Updater** in the bottom corner (`CryptoKit` SHA-256 + `codesign` verified).

---

## Modes & Presets

### Trackpad Feel Presets (`VibeEngine`)

| Preset | What It Feels Like | Under-the-Hood Signal & Band |
|---|---|---|
| **Bass Only** | Deep 808 weight and clean kick-drum thumps | Sub-bass bed (`62–100 Hz`) + pitch-dropping kick (`62–142 Hz`) + Drop-Bloom |
| **Rhythm + Bass** | Full dual-layer drum pocket with crisp snare snaps | Sub/kick foundation layered with transient snaps (`176–206 Hz`) |
| **Cinema** | IMAX / DualSense feel — calm during dialogue, huge on impacts | Center-dialog suppression + `< 78 Hz` LFE swells, footsteps, punches & explosions |
| **Lyrics** | **Velvet Voice** — warm, rattle-free vocal articulation | Wiener Mid/Side + 512-pt Boersma/Comb `f0` + Order-14 LPC `F1+F2` (`≤ 2,320 Hz`), `1.36×` FOF OLA, `≤ 0.48` ceiling & soft `1.65–2.34 kHz` airy consonants |
| **Full Song** | Vocals and bass woven together, shifting to drums on instrumentals | Deep sub/kick (`62–132 Hz`) paired with pitch-synchronous `F1 + F2` vocals |
| **Subtle** | Featherweight background groove made for coding, reading, or focus | Gentle low-frequency tactile pulse |

### Keyboard Lighting Modes (`VibeLightEngine`)

| Mode | What It Looks Like | Driven By |
|---|---|---|
| **Music Glow** | Smooth optical wave riding bass swells up to 100% of your Mac brightness | Sub-bass + mid-harmonics + Drop-Bloom (with optional `24%` Soft Base Glow) |
| **Beat Pulse** | Crisp rhythmic flashes with silky decay tails | Kick & snare transients |
| **Vocal Glow** | Expressive shimmer that follows the singer and lead melody | Isolated center vocals & melodic phrasing |
| **Calm Breath** | Slow, meditative breathing glow — no music required | Internal `~5.6 s` cosine wave (zero audio capture, near-zero CPU) |

### Multi-Finger Silent Draw Mode (`60–215 Hz`, up to 10 fingers)

Flip on **Draw** whenever you want to turn your trackpad into a silent tactile sketchpad — choose from 4 physical textures:

| Texture | How It Responds Under Your Fingers |
|---|---|
| **Regular** | Fine textured pencil grain on slow strokes that melts into a smooth resonant glide as you speed up |
| **Micro-Clicks** | Crisp, discrete mechanical detent ticks spaced at fixed physical travel intervals |
| **Strings** | 8 virtual vertical bass strings (`65–204 Hz`) that pluck cleanly as your fingers strum across the pad |
| **Elastic** | Tightening tension ticks (`76–200 Hz`) as you pull away from touch-down, with a two-pulse snap-back recoil on lift |

---

## How It Works

```text
 System Audio (CATapDescription) ──┐
                                   ├──▶ AudioAnalyzer (100 Hz vDSP) ──┬──▶ VibeEngine (MultitouchSupport) ──▶ Force Touch Trackpad
 Live Mic (CoreAudio input) ───────┘    Mid/Side · F0/F1/F2 · Bloom   └──▶ VibeLightEngine (CoreBrightness) ──▶ Keyboard Backlight
```

1. **Driverless Capture:** Uses macOS 14.2+ CoreAudio Process Taps (`CATapDescription(stereoMixdownOfProcesses:)`) to listen locally to system or per-app audio — no virtual audio devices or kernel extensions.
2. **Single-Pass 100 Hz DSP:** A zero-allocation stereo Mid/Side ring buffer feeds `Accelerate`/`vDSP` 2048-pt FFTs, onset detectors, `~2.5 s` Drop-Bloom contrast, and 1024-pt Velvet Voice pitch/formant extraction (`F1 + F2`).
3. **Hardware-Safe Actuation:** `VibeEngine` synthesizes normalized multi-tone waveforms via `MultitouchSupport.framework` (`MTActuator*`, direct-CF hot path), while `VibeLightEngine` drives `KeyboardBrightnessClient` with Stevens' perceptual gamma scaling and `commit: false`.
4. **Instant Zero-CPU Sleep:** Cancels the DSP/haptic timer completely after `~2.5 s` of silence (`<-58 dBFS`) and wakes instantaneously the moment audio resumes.

<details>
<summary><b>Explore the codebase structure (7 files, pure Swift)</b></summary>
<br>

| File | Role |
|---|---|
| [`VibePADApp.swift`](VibePADApp.swift) | Menu bar `NSStatusItem`, `PeaceIconAnimator`, dual-engine `VibeController`, First-Time Setup, SwiftUI popover (`Trackpad` & `Keyboard Lighting`), `Mac Haptics` meter, `⌥⇧V` hotkey, `SMAppService`, and `SIGTERM`/`SIGINT` cleanup |
| [`VibeEngine.swift`](VibeEngine.swift) | `MultitouchSupport.framework` bridge, direct-CF actuation, Drop-Bloom, Velvet Voice thread, 4-texture Draw, Live Mic claps, Mac Haptics, and 4-Finger Tap recognizer |
| [`VibeLightEngine.swift`](VibeLightEngine.swift) | `CoreBrightness.framework` (`KeyboardBrightnessClient`) optical engine with Stevens' gamma curve, 4 modes, Keep Soft Base Glow, ALS hand-back, and brightness restoration |
| [`AudioAnalyzer.swift`](AudioAnalyzer.swift) | Single-pass 100 Hz CoreAudio Process Tap + Live Mic input, `0.5 s` noise calibration, Clap/Drop-Bloom/Cinema/Velvet Voice DSP, and zero-polling Call/Output/Ringtone/App Focus monitors |
| [`VibeUpdater.swift`](VibeUpdater.swift) | On-demand GitHub release checker with `CryptoKit` SHA-256 + `codesign` verification and atomic app swap/relaunch |
| [`Info.plist`](Info.plist) | Background agent (`LSUIElement = true`), audio/mic usage descriptions, minimum macOS `14.2`, version `4.0.0` |
| [`build.sh`](build.sh) | Builds Universal (`arm64` + `x86_64`) `VibePAD.app`, compiles `AppIcon.icns` + `Assets.car` from `image.jpeg`, and ad-hoc signs it |

</details>

---

## Compatibility & Safety

### Supported Macs & Hardware

| Hardware / OS | Status | Notes |
|---|---|---|
| **Apple Silicon & Intel Macs (`macOS 14.2+`)** | ✅ Supported | Universal (`arm64` + `x86_64`) binary; macOS Sonoma 14.2+ required for driverless CoreAudio Process Taps |
| **MacBook Force Touch Trackpad (2015+)** | ✅ Supported | Full `VibeEngine` presets, 4-texture Draw, Mac Haptics & 4-finger tap |
| **Magic Trackpad 2 or newer** | ✅ Supported | Works seamlessly as an external Force Touch tactile surface |
| **MacBook Backlit Keyboard** | ✅ Supported | Native `CoreBrightness.framework` (`KeyboardBrightnessClient`) control |
| **Mac App Store** | ⚠️ Direct Download Only | Distributed directly on GitHub because MAS sandboxing restricts `MultitouchSupport` & `CoreBrightness` |

### Hardware & Optical Safety Guarantees

VibePAD is engineered so you can leave it running all day with complete peace of mind:

| Protection | Hard Limit | Why It Matters |
|---|---|---|
| **Taptic Engine Ceiling** | `hardMaxLevel ≤ 0.90` (`Lyrics ≤ 0.48`) | Never overdrives the Force Touch motor past normal operating strength |
| **Normalized Waveforms** | Multi-tone amplitudes sum to `1.0`; `3.0–40.0 ms` pulses | Prevents driver stalling and keeps normal trackpad clicks crisp |
| **Safe Frequency Windows** | `60–215 Hz` tactile/Draw/Mac Haptics; `≤ 2,420 Hz` Velvet Voice | Rich physical feel without harsh high-frequency buzz or rattle |
| **Zero-Wear Keyboard Fades** | `commit: false` + `≥ 0.008` delta throttle + exact restore | Writes directly to live backlight state with **zero SSD or NVRAM wear** |
| **Strict `isFinite` Guards** | Every DSP, haptic & brightness value checked for `NaN`/`Inf` | Hardware APIs are never fed invalid floating-point numbers |

---

## FAQ

<details>
<summary><b>Is VibePAD safe for my MacBook's trackpad and keyboard?</b></summary>
<br>
Yes! VibePAD caps trackpad actuation strictly at <code>≤ 0.90</code> of normal Force Touch click strength (and <code>≤ 0.48</code> for vocal modes), normalizes all multi-tone waveforms, and pauses automatically while you click or drag. Keyboard lighting updates use volatile <code>commit: false</code> fades so nothing is repeatedly written to NVRAM or your SSD, and your native brightness + Auto-Brightness curve are restored whenever lighting stops.
</details>

<details>
<summary><b>Why does VibePAD ask for "System Audio Recording Only" permission?</b></summary>
<br>
Starting in macOS 14.2, Apple provides built-in CoreAudio Process Taps so apps can react to playing sound without installing third-party kernel/audio drivers like BlackHole. macOS labels this permission "System Audio Recording", even though VibePAD only computes live frequency envelopes in memory and immediately discards every buffer — zero audio is ever saved or transmitted.
</details>

<details>
<summary><b>Why does VibePAD require macOS 14.2 or newer?</b></summary>
<br>
Apple introduced driverless CoreAudio Process Taps (<code>CATapDescription</code>) in macOS 14.2 Sonoma. Relying on that native API keeps VibePAD lightweight, reliable, and free of third-party virtual audio drivers.
</details>

<details>
<summary><b>How do I update VibePAD when a new release comes out?</b></summary>
<br>
Click the small circular refresh icon in the bottom-right corner of the VibePAD popover. It checks GitHub's latest release on demand, verifies the download's SHA-256 checksum against <code>SHA256SUMS.txt</code> and its code signature, swaps the app bundle atomically, and relaunches for you.
</details>

---

## Version Milestones

| Version | Milestone | Key Additions | Key Refinements | Retired / Replaced |
|---|---|---|---|---|
| **[V1 (`1.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v1.0.0)** | Initial Force Touch Music Surface | Driverless macOS 14.2+ `CATapDescription` capture, 2048-pt `vDSP` FFT, `MultitouchSupport` bridge, 6 presets, Draw mode, 3 themes, Velvet Fade-In, 4-Finger Tap, Auto-Pause (`Call`, `Low Power`, `Headphones Only`), Auto-Sleep, `⌥⇧V` hotkey, Launch at Login | Replaced `nospeaker` speech synthesis with live system audio capture & low-frequency tactile synthesis | Virtual audio driver requirement (no BlackHole / kexts) |
| **[V2 (`2.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v2.0.0)** | Process Isolation, Ringtone Sync & Deep Vocal DSP | **App Focus** (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`), **Ringtone Vibration Sync**, `Micro-Clicks` Draw texture, inline bubble dropdowns | `21.3 ms` phoneme window, Wiener Mid/Side isolation, 512-pt Boersma/Comb `f0`, Order-14 LPC `F1 < F2 < F3`, pitch-synchronous OLA | Global-only audio capture limitation when focusing a single app |
| **[V3 (`3.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v3.0.0)** | Cinema Mode, Velvet Voice, 4 Draw Textures & Mac Haptics | **Cinema** preset (dialog suppression + `< 78 Hz` LFE), `Strings` & `Elastic` silent Draw textures, **Mac Haptics** (`Volume`, `Mute`, `Brightness`, `Space Swipe`, `App Switch`), per-app Feel preset memory | Re-engineered `Lyrics` into rattle-free **Velvet Voice** (`≤ 0.48` ceiling, `F1+F2 ≤ 2,320 Hz`, `24 ms` tongue-slew, `1.36×` FOF OLA); moved Velvet Fade-In & Ringtone Sync into seamless background features | Standalone `Rhythm` preset (merged into `Rhythm + Bass`); harsh `F3` (`≤ 4.2 kHz`) & `2.6–8.2 kHz` sibilance bursts; extra Fade-In / Ringtone UI toggles |
| **[V4 (`4.0.0`, Build 15)](https://github.com/swaypeak/VibePAD/releases/tag/v4.0.0)** | Dual-Engine Tactile + Keyboard Optical Architecture | **`VibeLightEngine`** (`CoreBrightness`, 4 modes, 1:1 `MAC SYNC`, `Keep Soft Base Glow`, full native ALS hand-back, zero-write sleep/wake recovery), **`Trackpad` · `Keyboard Lighting`** switcher, single-pass 100 Hz shared DSP, **Drop-Bloom (`1.18×`)**, **Live Mic + Clap Ripples**, dedicated **Mac Haptics meter & slider** (active in Draw), shared **App Focus**, dual **4-Finger Tap + 4-step cycle**, First-Time Setup, **`VibeUpdater`** SHA-256 self-updater, V4 icon | Renamed `HapticEngine.swift` → `VibeEngine.swift`; direct-CF hot path; Swift 6 strict-concurrency clean (`arm64` + `x86_64`); restored V1 kick punch & weight (`14.0–18.5 ms` pulses, `44 ms` decay, tuned 100 Hz onset deltas) | `HapticEngine.swift`; independent keyboard brightness scaling; trackpad clicks on Keyboard Lighting UI actions; `!isDrawMode` block on Mac Haptics; idle/wake `CoreBrightness` writes |

Want every single technical detail from V1 through V4? Read the full changelog in **[`V1_TO_V4_RELEASE_NOTES.md`](V1_TO_V4_RELEASE_NOTES.md)**.

---

## Credits

Created by **SwayPeak**. Started from [`os6/nospeaker`](https://github.com/os6/nospeaker)'s `MultitouchSupport.framework` haptic bridge (by **os6** & **shiwang**), and evolved into SwayPeak's dual-engine CoreAudio/vDSP tactile and `CoreBrightness` optical architecture.

## License and Attribution

| Component | License | Attribution Requirement |
|---|---|---|
| **VibePAD** source & releases | [MIT License](LICENSE) (`Copyright (c) 2026 SwayPeak`) | Include the copyright and permission notice in copies or substantial portions of the Software |
| Adapted `MultitouchSupport` bridge | [MIT License](LICENSE) (`Copyright (c) 2026 Cody Collier`, [`os6/nospeaker`](https://github.com/os6/nospeaker)) | Keep the upstream copyright and permission notice alongside VibePAD's |

<p align="center">
  <sub>© 2026 SwayPeak. Not affiliated with Apple Inc. MacBook, Force Touch, and CoreAudio are trademarks of Apple Inc.</sub>
</p>
