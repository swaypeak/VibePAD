<div align="center">
  <img src="docs/brand/icon.png" width="132" height="132" alt="VibePAD icon">

  <h1><b>VibePAD V5</b></h1>

  <p>
    <b>Acoustics you can feel. Optics you can see. Engineering you can inspect live.</b><br>
    A native macOS acoustic studio in your menu bar — uniting Force Touch trackpad haptics,<br>
    MacBook keyboard lighting, embedded TinyML scene intelligence, wireless AirPods phase sync,<br>
    custom <code>.vibepad</code> studio rigs, and real-time kernel &amp; actuator telemetry.
  </p>

  <p>
    <a href="https://github.com/swaypeak/VibePAD/releases/latest/download/VibePAD-v5.0.0.dmg">
      <img alt="Download VibePAD V5 for macOS" src="https://img.shields.io/badge/%E2%AC%87%20Download%20for%20macOS-VibePAD%20v5.0.0%20(.dmg)-0a84ff?style=for-the-badge&logo=apple&logoColor=white">
    </a>
  </p>

  <p>
    <i>~ Pure Swift 6 · Zero third-party dependencies · macOS 14.2+ · Apple Silicon &amp; Intel · Zero virtual audio drivers ~</i>
  </p>

  <p>
    <img alt="macOS 14.2+" src="https://img.shields.io/badge/macOS-14.2%2B-1d1d1f?style=flat-square&logo=apple&logoColor=white">
    <img alt="Universal Binary" src="https://img.shields.io/badge/Universal-arm64%20%7C%20x86__64-0a84ff?style=flat-square">
    <img alt="Swift 6 Strict Concurrency" src="https://img.shields.io/badge/Swift%206-strict%20concurrency%20%C2%B7%200%20deps-34c759?style=flat-square&logo=swift&logoColor=white">
    <img alt="Embedded TinyML" src="https://img.shields.io/badge/TinyML-%3C%204%20KB%20vDSP%20MLP-ff375f?style=flat-square">
    <a href="https://github.com/swaypeak/VibePAD/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/swaypeak/VibePAD/total?style=flat-square&color=bf5af2&label=downloads"></a>
    <a href="#license-and-attribution"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-ff9f0a?style=flat-square"></a>
  </p>

  <p>
    <a href="#meet-vibepad-v5">Meet V5</a> ·
    <a href="#getting-started">Getting Started</a> ·
    <a href="#engine-architecture--internals">Engine Specifics</a> ·
    <a href="#modes-presets--draw-20">Modes &amp; Draw 2.0</a> ·
    <a href="#vibe-studio--live-telemetry">Studio &amp; Telemetry</a> ·
    <a href="#themes-mac-haptics--daily-polish">Themes &amp; Mac Haptics</a> ·
    <a href="#compatibility-safety--6-tier-qa">Safety &amp; QA</a> ·
    <a href="#version-milestones">Version Milestones</a>
  </p>
</div>

---

## Meet VibePAD V5

Most music visualizers stay trapped inside pixels on a screen. **VibePAD V5** turns the physical aluminum, glass, and backlight of your MacBook into a responsive acoustic instrument — living quietly inside a single menu bar icon with **zero Dock clutter**, **zero virtual audio drivers** (no BlackHole or kernel extensions), and **zero third-party packages**.

Rebuilt from the ground up into a modular **Swift 6 strict-concurrency** architecture (`Sources/{Core,Audio,Trackpad,Lighting,Monitors,Studio,Telemetry,Updater,App,UI}`), V5 brings four dedicated workspaces together under one roof:

- **`Vibe Haptics` (`VibeEngine` + `DrawModeEngine`)** — Sculpted `60–215 Hz` Force Touch sub-bass, kick punch, IMAX cinema rumble, pitch-synchronous **Velvet Voice** vocals, **Draw 2.0** (`Regular`, `Micro-Clicks`, 808/Snare `Drum Pads`, concentric `Ripple`), and **18 zero-polling `Mac Haptics` system detents**.
- **`Vibe Light` (`VibeLightEngine`)** — A `2×3` suite of native `CoreBrightness` keyboard backlight modes (`Music Glow`, `Beat Pulse`, `Cinema Glow`, `Vocal Glow`, `Auto Scene`, `Calm Breath`) with 1:1 bidirectional **`MAC SYNC`** hardware brightness and verified Ambient Light Sensor hand-back.
- **`Vibe Studio`** — An audiophile rig designer with a live engine scope, 7-parameter custom rig tuning, 3 signature starter rigs, an off-main `122 BPM` zero-audio **`Test Beat`** synth, **`HOLD A/B`** compare, and shareable **`.vibepad`** files.
- **`Telemetry`** — A 100% real-time hardware & kernel diagnostics console showing TinyML scene inference in microseconds, Bluetooth ring-buffer sync, Mach `CPU %` & `phys_footprint` RAM, end-to-end latency splits, live event logs, and a 1-tap physical **`Actuator Self-Test`** (`0.0%` CPU the instant you close the tab).

Underneath all four tabs sit two new core coordinators: **`Vibe Intelligence`** (an embedded `< 4 KB` `vDSP` neural network classifying acoustic scenes in `< 2 µs`) and **`Vibe Link`** (aligning trackpad haptics and keyboard light to wireless AirPods / Bluetooth headphones down to the millisecond).

> [!TIP]
> **100% Local, Private & Zero-Telemetry-Out:** Every FFT, TinyML inference, and microphone buffer is processed transiently in RAM and discarded immediately. **No audio is ever recorded, written to disk, or transmitted**, and VibePAD opens **zero background network sockets** unless you explicitly click the corner self-updater.

---

## Getting Started

### 1. Download & Install (Recommended)

1. Download **[`VibePAD-v5.0.0.dmg`](https://github.com/swaypeak/VibePAD/releases/latest/download/VibePAD-v5.0.0.dmg)** (or [`VibePAD-v5.0.0.zip`](https://github.com/swaypeak/VibePAD/releases/latest)) from the [Latest Release](https://github.com/swaypeak/VibePAD/releases/latest).
2. Open the `.dmg` and drag **VibePAD.app** into **`/Applications`**.
3. Launch **VibePAD** — click the animated peace-sign icon in your macOS menu bar!

*(Upgrading from V4? VibePAD V5 automatically migrates your V4 preferences and onboarding state on first launch. New users get a one-time **First-Time Setup** preview with an instant **I'll learn it myself** skip button.)*

> [!IMPORTANT]
> **First-launch macOS Gatekeeper notice:**
> Because VibePAD is free, open-source, and signed without a paid Apple Developer ID notarization certificate, macOS may ask you to confirm the first launch once:
>
> - **Fastest one-liner (Terminal):**
>   ```bash
>   xattr -cr /Applications/VibePAD.app
>   ```
> - **Or via Finder:** Right-click **VibePAD.app** in `/Applications` → **Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**).

### 2. Build & Verify From Source

Requires **macOS 14.2+** (Sonoma, Sequoia, Tahoe, or newer) and Xcode Command Line Tools (`swiftc`, `lipo`, `iconutil`, `codesign`; `actool` optional for `Assets.car`):

```bash
git clone https://github.com/swaypeak/VibePAD && cd VibePAD
./build.sh
open build/VibePAD.app
```

Run the full **6-Tier Swift 6 + Thread Sanitizer + 100k Fuzzing QA Suite** locally:

```bash
./test.sh
```

*(Note: `./build.sh` automatically provisions a local persistent code-signing identity via `scripts/ensure_local_signer.sh` when available so macOS TCC remembers your System Audio & Microphone permissions across rebuilds.)*

---

## Engine Architecture & Internals

VibePAD V5 is built like a real-time DSP kernel rather than a web wrapper: **zero hot-path heap allocations**, **zero blocking `usleep()` calls anywhere in `Sources/`**, and **one single shared 100 Hz analysis pass** feeding every surface simultaneously (`~0.50%` combined CPU when active; **`0.0%` CPU** when silent or sleeping).

```text
 System Audio (CATapDescription) ──┐
   44.1–192 kHz (2:1/4:1 decimated)├──▶ AudioAnalyzer (100 Hz vDSP) ──▶ Vibe Intelligence (< 4 KB MLP, 10 Hz, < 2 µs)
 Live Mic (Float32 / Int16 / Int32)┘     2048-pt + 512-pt FFT · LPC                       │
                                         Phase-Vocoder 808 · BeatGrid                     ▼
                                                                           Vibe Link (64-Slot BT Delay Ring)
                                                                           130 ms BT sync · 400 ms Velvet Fade
                                                                            ┌─────────────┴─────────────┐
                                                                            ▼                           ▼
                                                                 VibeEngine + Draw 2.0          VibeLightEngine
                                                                MultitouchSupport (CF)      CoreBrightness ObjC IMPs
                                                               60–215 Hz · Velvet Voice    XPC Coalesced · ALS Safe
                                                                            │                           │
                                                                            ▼                           ▼
                                                                  Force Touch Trackpad        Keyboard Backlight
```

### 1. `AudioAnalyzer` — Single-Pass 100 Hz CoreAudio + `vDSP` Acoustic Engine
Located in [`Sources/Audio/`](Sources/Audio), `AudioAnalyzer` drives both haptics and keyboard optics from one shared pass without duplicate taps or redundant FFTs:
- **Driverless Process Taps & High-Rate DAC Decimation:** Captures global system audio or isolated per-app streams via macOS 14.2+ `CATapDescription(stereoMixdownOfProcesses:)`. Audiophile `96 kHz` / `192 kHz` (`> 64 kHz`) DAC streams undergo zero-allocation `2:1` / `4:1` box decimation down to `~44.1 / 48 kHz` with dynamic bin mapping (`210–4,030 Hz`), while Live Mic natively decodes `Float32`, `Int16`, and `Int32` PCM buffers.
- **Dual-Window Spectral & Phase-Vocoder Analysis:** Combines a `2048-pt` main `vDSP` FFT with an anti-aliased `512-pt` (`10.7 ms`) fast transient window (eliminating sub-bass aliasing / false double-kicks on clean 808s), `vDSP_sve` vectorized band power sums, and **Phase-Vocoder instantaneous frequency tracking** locking onto sustained `808` bass pitches within `< 1.5 Hz`.
- **Conditional Side-FFT & Closed-Popover Elision:** Automatically skips the stereo Side-channel FFT whenever the active mode doesn't require Mid/Side separation (`Bass Only`, `Subtle`, `Beat Pulse`), and emits `TactileFrame.emptySpectrum` (`0` allocations) whenever the menu bar popover is closed.
- **Measured-`dt` Filters, BeatGrid & Dual-Stage AGC:** Uses exact continuous-time decay (`exp(-dt / τ)`), `BeatGridTracker` (tempo lock, swing pocket, double-time autofeel, predictive sub-tick downbeat alignment), and `DropAndDynamicsTracker` (rolling `~2.5 s` `1.18×` **Drop-Bloom**, tape-stop pitch dives, climax lift, and dual-stage post-drop AGC that prevents inter-beat pumping).
- **Velvet Voice Articulatory DSP (`1024-pt` / `21.3 ms`):** Isolates center vocals via Wiener stereo Mid/Side masking (with P/B plosive & synth rejection), extracts `75–680 Hz` fundamental pitch (`f0`) via 512-pt Boersma Hann-normalized autocorrelation + harmonic-minus-valley comb scoring, and tracks ordered `F1 + F2` formants (`≤ 2,320 Hz`) via `12 kHz` Order-14 Linear Predictive Coding (LPC) + 3-frame onset-reset median filtering.

### 2. `Vibe Intelligence` — Embedded `< 4 KB` `vDSP` TinyML Scene Classifier
Located in [`Sources/Core/VibeIntelligence.swift`](Sources/Core/VibeIntelligence.swift) (offline trainer in [`scripts/train_vibe_intelligence.swift`](scripts/train_vibe_intelligence.swift)):
- **Frozen `12 → 24 → 16 → 6` Multilayer Perceptron:** Packs `814` IEEE-754 floats (`3,256` bytes — **under `4 KB`**) executed purely through `Accelerate`/`vDSP` matrix-vector primitives (`99.83%` validation / `98.83%` held-out accuracy across synthetic and acoustic scenes).
- **Sub-2-Microsecond Footprint:** Runs at `10 Hz` in **`< 2 µs` per inference** (`< 0.01%` CPU) with **zero heap allocations** and **zero GPU or Apple Neural Engine wakeups**.
- **Hysteresis & Local Taste Profile:** Applies `~350 ms` continuous-time softmax hysteresis so scenes never flicker mid-phrase, enforces genre-isolation anti-interference rules (Rock/Metal, Orchestral, Jazz/Funk, Phonk/Dubstep, Amapiano, Ambient), and blends a `< 1 KB` bounded (`±0.12`) local `VibeTasteProfile` that subtly adapts to the presets you favor.

### 3. `Vibe Link` — Wireless Delay Compensator & Single-Clock Coordinator
Located in [`Sources/Core/VibeLink.swift`](Sources/Core/VibeLink.swift), `Vibe Link` keeps your fingers, eyes, and ears locked to the same downbeat:
- **64-Slot Bluetooth / AirPods `DelayCompensator` (`640 ms` @ `100 Hz`):** Zero-allocation ring buffer delaying tactile and optical frames by `CoreAudio HAL latency + 130 ms calibrated Bluetooth baseline + per-device UID offset (-50…+100 ms)` (adjustable per audio device from the Right-Click menu, and automatically bypassed at `0 ms` for `Live Mic` and `Ringtone Sync`).
- **Phase-Locked Cross-Engine Transitions:** Coordinates a unified `400 ms` **Velvet Fade-In** out of silence, **Pre-Drop Breath → Drop-Bloom** detonation lock, predictive sub-tick downbeat alignment (`beatConfidence > 0.75`), **`80 ms` fast-AGC + `45 ms` de-click** across track skips / Apple Music Automix crossfades, **`22 ms` Taptic-to-Mic chassis self-echo blanking**, and interactive **Draw 2.0 / 4-Finger Tap → Keyboard Light** flash pulses.

### 4. `VibeEngine` & `DrawModeEngine` — Force Touch Tactile Synthesis
Located in [`Sources/Trackpad/`](Sources/Trackpad):
- **Reusable CoreFoundation Actuation Templates:** Pre-allocates `1-`, `2-`, and `3-tone` `CFMutableDictionary` waveform templates with sustain elision — driving `MultitouchSupport.framework` (`MTActuator*`) directly with zero per-tick dictionary allocations, `mach_wait_until` high-precision timing, and a semaphore-parked (`0%` idle CPU) pitch-synchronous Velvet Voice thread.
- **Studio Tactile Physics:** Combines a **Soft-Knee Hardware Limiter** (`0.78 → 0.90` ceiling; `Lyrics ≤ 0.48`), **Taptic Resonance EQ** (`60–215 Hz`), **Beater + Boom 2-Stage Kick** (`14.0–18.5 ms` pulse, `44 ms` critically damped decay), sub-bass sidechain ducking, aftershock tails, and **`~60 ms` Zero-Click Auto-Ducking** reconciled against `NSEvent.pressedMouseButtons` (never getting stuck ducked).
- **Active-Trackpad Routing & Wake Re-Anchoring:** Dynamically routes haptics across built-in MacBook Force Touch trackpads and external Magic Trackpad 2+ units, automatically re-anchoring `MTDevice` handles across sleep/wake cycles.

### 5. `VibeLightEngine` — Conjoined `CoreBrightness` Optical Engine
Located in [`Sources/Lighting/VibeLightEngine.swift`](Sources/Lighting/VibeLightEngine.swift):
- **Direct ObjC Runtime IMP Dispatch & XPC Coalescing:** Resolves `KeyboardBrightnessClient` and `BrightnessSystemClient` selectors into typed C function pointers (`@convention(c)`) at startup, using **Hardware-Interpolated XPC Coalescing** to cut `corebrightnessd` XPC wakeups by **`~55%`** while `commit: false` guarantees **zero SSD / NVRAM flash wear**.
- **Bidirectional `1:1 MAC SYNC` & Fine-Step Arbitration:** Tracks external F5/F6 and Control Center adjustments in real time with `1/64`-step (`Option+Shift+F5/F6`) echo tolerance (`≤ 0.008`), glides **upward** to your target brightness on pause/silence (never dipping dark first), blocks all XPC writes during display/clamshell sleep, and verifies native macOS Ambient Light Sensor restoration via hardware readback (`KeyboardBacklightABSuspend == 0`).
- **Eye-Comfort Optical Physics:** Pairs a scene-aware rolling peak normalizer (`1.38` perceptual gamma) with zero-lag transient bypass, `±8%` vocal vibrato shimmer, and **`> 145 BPM` High-Tempo Anti-Flicker** smoothing.

---

## Modes, Presets & Draw 2.0

### 6 Trackpad Feel Presets (`VibeEngine`)

| Preset | What It Feels Like | Signal & Synthesis Pipeline |
|---|---|---|
| **Bass Only** | Deep 808 weight and critically damped kick-drum thumps | `62–100 Hz` sub bed + Phase-Vocoder 808 lock + `62–142 Hz` Beater+Boom kick + Drop-Bloom |
| **Rhythm + Bass** | Full dual-layer drum pocket with crisp snare-wire snaps | Sub/kick foundation + sidechain-ducked `176–206 Hz` rhythmic transients & swing pocket |
| **Cinema** | IMAX / DualSense mode — serene during dialogue, massive on impacts | Active center-dialog & P/B plosive suppression + `< 78 Hz` LFE swells, footsteps & explosions |
| **Lyrics** | **Velvet Voice** — warm, rattle-free vocal articulation | `21.3 ms` Wiener Mid/Side + Boersma/Comb `f0` + Order-14 LPC `F1+F2` (`≤ 2,320 Hz`), `24 ms` tongue-slew, `1.36×` Gaussian FOF OLA, `≤ 0.48` ceiling & `1.65–2.35 kHz` airy consonants |
| **Full Song** | Vocals, bass, and chorus snare snap woven together seamlessly | Deep sub/kick (`62–132 Hz`) fused with Velvet Voice `F1+F2` & automatic instrumental groove fallback |
| **Subtle** | Featherweight background pulse built for deep focus or coding | Low-duty-cycle `60–115 Hz` micro-pulse with Side-FFT elision |

### 6 Keyboard Lighting Modes (`VibeLightEngine` `2×3` Grid)

| Mode | What It Looks Like | Optical Driver |
|---|---|---|
| **Music Glow** | Smooth full-range wave riding bass swells up to 100% of your Mac brightness | Sub-bass + mid-harmonics + Drop-Bloom (`24%` optional Soft Base Glow) |
| **Beat Pulse** | Crisp kick/snare flashes with zero-lag attack and silky decay tails | Fast `10.7 ms` transient bypass + dual-layer bass/snare contrast |
| **Cinema Glow** *(New in V5)* | Calm ambient floor during dialogue that erupts on LFE rumbles and impacts | Dialog-suppressed `< 78 Hz` LFE envelope + wide dynamic headroom |
| **Vocal Glow** | Expressive shimmer breathing with the singer's phrasing and vibrato | Center-isolated vocals + `±8%` vibrato shimmer |
| **Auto Scene** *(New in V5)* | Automatically morphs optical curves from intimate verses to explosive drops | Driven live by **`Vibe Intelligence`** TinyML scene probabilities |
| **Calm Breath** | Meditative `5.6 s` cosine breathing glow — no music or audio tap required | Pure 30 Hz internal oscillator (`0%` audio DSP CPU) |

### Multi-Finger Silent Draw 2.0 (`60–215 Hz`, `< 1 ms` Event-Driven `125 Hz`)

Turn on **Draw** to transform your MacBook or Magic Trackpad into a 10-finger silent tactile instrument (`0%` CPU auto-sleep after `250 ms` idle, sensor-normalized pressure, plus synchronized `Vibe Link` keyboard flashes):

| Texture | Physical Response Under Your Fingers |
|---|---|
| **Regular** | Fine textured pencil grain on slow strokes melting into a lush resonant glide as finger velocity rises |
| **Micro-Clicks** | Crisp, critically damped mechanical detent ticks triggered at fixed physical travel intervals |
| **Drum Pads** *(New in V5)* | Splits the glass into velocity-sensitive zones firing isolated 2-stage **808 Kick** and **Crisp Snare** voice chains |
| **Ripple** *(New in V5)* | Launches a 5-ring critically damped concentric wave outward from each touch impact |

---

## `Vibe Studio` & Live `Telemetry`

### `Vibe Studio` — Build & Share Custom `.vibepad` Rigs
- **Live Engine Scope & 7-Slider Rig Editor:** Sculpt `Sub Weight`, `Snap Weight`, `Vocal Weight`, `Drop Boost`, `Pitch Bias (Hz)`, `Light Floor`, and `Light Contrast Gamma` with zero-stutter deferred persistence on 120 Hz ProMotion drags.
- **3 Built-In Signature Rigs + `"Base From ▾"` Cloner:** Start immediately with **`808 Earthquake`**, **`Crispy Vinyl Pocket`**, or **`Late-Night Desk Whisper`**, or clone any built-in Feel preset as a starting point.
- **Off-Main `Test Beat` & `HOLD A/B` Compare:** Audition rigs in complete silence using the built-in **`122 BPM` `Test Beat`** generator, and press-and-hold **`HOLD A/B`** to compare against stock physics instantaneously.
- **`.vibepad` Sharing:** Copy/paste rig JSON, export `.vibepad` files (`com.vibepad.preset`), or double-click any `.vibepad` file in Finder to import (protected by strict schema & finite-bounds sanitization).

### `Telemetry` Tab — 100% Real Kernel & Hardware Diagnostics
- **Live Sub-Engine Sparklines & Metrics:** Real-time `Canvas` curves and counters for **`Vibe Intelligence`** (active scene, softmax confidence `%`, `µs` inference latency), **`Vibe Link`** (`Wired` vs `BT Sync`, `+ms` delay, 64-slot ring fill, Velvet Fade `%`, self-echo blanking), **`Lighting Engine`** (`CoreBrightness` XPC `Hz`, coalescing savings `%`, write `ms`), **`Haptics Engine`** (actuation latency sparkline, pulse cadence `Hz`, motor pitch `Hz`), and **`Audio Analyzer`** (`SUB`/`KICK`/`RHY`/`VOC` separation bars, `808 Hz`, bass centroid, locked `BPM`).
- **Trackpad Health & 1-Tap `Actuator Self-Test`:** Monitors actuator timing consistency (`%` + `±ms` jitter), skipped/ducked frames, duty-cycle load (`%`), session pulse count, and thermal state — plus a 1-tap **`Actuator Self-Test`** running a calibrated **`72 Hz → 128 Hz → 186 Hz`** physical Force Touch sweep with measured pass/fail diagnostics.
- **Pipeline Latency Split, Event Micro-Log & 1-Click `Snapshot`:** Visualizes end-to-end latency across **Audio Capture → DSP + TinyML → Haptic / Light Trigger**, streams live trigger tags (`KICK`, `SNARE`, `DROP`, `VOCAL`, `CLAP`, `LFE`, `MAC`, `FLASH`, `SWEEP`), reads real Mach kernel `CPU %` (`TASK_THREAD_TIMES_INFO`) and Activity Monitor `RAM MB` (`TASK_VM_INFO.phys_footprint`), copies a full diagnostic report in one click, and tears down to **`0.0%` CPU** the moment you switch tabs or close the popover.

---

## Themes, `Mac Haptics` & Daily Polish

- **5 Distinct Themes (Including True `Liquid Glass` & Scoped `A25X Black Studio`):**
  - **`Liquid Glass`** — Configures macOS 26+'s native `NSPopoverFrame` `NSGlassEffectView` directly to `.clear` for a single-pass optical lens with true wallpaper refraction, specular membranes, and prismatic edge rims.
  - **`Clear Glass`** — Classic `.regular` neutral frosted macOS translucency.
  - **`Black & White`** — Pure `#000000` monochrome contrast.
  - **`System Accent`** — Dynamically matches your macOS accent color.
  - **`A25X Black Studio`** — Strictly scoped hardware-console aesthetic (`#060607` OLED surface, `1 px` corner reticles, 3-LED signal stack, and bundled **`Exo 2`** + **`Saira Condensed`** typography — leaving standard SF Pro / SF Mono untouched across the other 4 themes).
- **18 Zero-Polling `Mac Haptics` Events + `Events ▾` Filter:** Independent intensity slider and 14-bar meter covering `Volume`, `Mute`, `Brightness`, `Space Swipe`, `App Switch`, plus **11 new V5 tactile events**: **Knurled Steel Scroller (`SCROLL`)**, **Screen-Edge Rubber Bumper (`EDGE`)**, **MagSafe/USB-C Charger (`PWR`)**, **Low-Battery `20%`/`10%` (`BATT`)**, **Gapless-Aware Track Skip (`TRACK`)**, **Play/Pause (`PLAY`)**, **AirPods/Headphones Connect (`AUDIO`)**, **External Monitor Dock (`DISP`)**, **Volume Mount/Eject (`DRIVE`)**, **Dark/Light Flip (`THEME`)**, and **Lid-Open Wake (`WAKE`)**.
- **App Focus, Live Mic V5 & Effortless Automation:**
  - **App Focus** (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`) shared across both engines with per-app preset memory and `0%` CPU pause teardown.
  - **Live Mic V5** with continuous minimum-statistics noise floor, `22 ms` Taptic echo blanking, **`Music & Claps` / `Voice & Everything`** filter, and **AirPods Stereo Protection** (keeps AirPods in high-quality stereo output by preferring the built-in Mac mic).
  - **Zero-Polling Auto-Pause** (`On a Call`, `Low Power Mode`, `Headphones Only`, `.critical` Palm-Cool Thermal Guard), **Ringtone Vibration Sync**, **`⌥⇧V`** global hotkey, dual **4-Finger Tap** toggles (4-step cycle), **Launch at Login** (`SMAppService`), and a snappy **One-Click Self-Updater** (`4.5 s` / `5.0 s` hard-deadline metadata check, `CryptoKit` SHA-256 + `codesign` verification).

<details>
<summary><b>Explore the modular V5 source tree (<code>Sources/</code>, <code>Tests/</code>, <code>Resources/</code>, <code>scripts/</code>)</b></summary>
<br>

| Path | Responsibility |
|---|---|
| [`Sources/Core/VibeTypes.swift`](Sources/Core/VibeTypes.swift) | Shared lock-free value types (`TactileFrame`, presets, sanitization primitives, defaults keys) |
| [`Sources/Core/VibeIntelligence.swift`](Sources/Core/VibeIntelligence.swift) | Embedded `12→24→16→6` `< 4 KB` `vDSP` TinyML scene classifier & `< 1 KB` `VibeTasteProfile` learner |
| [`Sources/Core/VibeLink.swift`](Sources/Core/VibeLink.swift) | 64-slot Bluetooth/HAL `DelayCompensator`, `400 ms` Velvet Fade, Drop-Bloom lock & self-echo blanking |
| [`Sources/Audio/AudioAnalyzer.swift`](Sources/Audio/AudioAnalyzer.swift) | Single-pass 100 Hz CoreAudio Process Tap + Live Mic engine, Phase-Vocoder 808 & Velvet Voice LPC DSP |
| [`Sources/Audio/BeatGridAndSyncDSP.swift`](Sources/Audio/BeatGridAndSyncDSP.swift) | `BeatGridTracker`, `DropAndDynamicsTracker`, `StudioAccessoryDSP`, and `VibratoTracker` |
| [`Sources/Audio/AudioMonitors.swift`](Sources/Audio/AudioMonitors.swift) | Zero-polling CoreAudio `AppFocusMonitor`, `CallActivityMonitor`, `OutputRouteMonitor` & `RingtoneMonitor` |
| [`Sources/Trackpad/VibeEngine.swift`](Sources/Trackpad/VibeEngine.swift) | `MultitouchSupport` bridge, reusable CF waveform templates, Studio Physics, Velvet Voice thread & 18 Mac Haptics |
| [`Sources/Trackpad/DrawModeEngine.swift`](Sources/Trackpad/DrawModeEngine.swift) | `< 1 ms` `125 Hz` event-driven Draw 2.0 (`Regular`, `Micro-Clicks`, 808/Snare `Drum Pads`, 5-ring `Ripple`) |
| [`Sources/Lighting/VibeLightEngine.swift`](Sources/Lighting/VibeLightEngine.swift) | `CoreBrightness` ObjC IMP engine, 6 lighting modes, 1:1 `MAC SYNC`, XPC coalescing & verified ALS hand-back |
| [`Sources/Monitors/SystemMonitors.swift`](Sources/Monitors/SystemMonitors.swift) | Zero-polling system monitors driving all 18 `Mac Haptics` categories & display/clamshell sleep-wake |
| [`Sources/Studio/VibeStudioModels.swift`](Sources/Studio/VibeStudioModels.swift) | `StudioPresetConfig`, 3 starter rigs, off-main `122 BPM` `Test Beat` synth & hostile-JSON-safe `.vibepad` codec |
| [`Sources/Telemetry/VibeTelemetryModels.swift`](Sources/Telemetry/VibeTelemetryModels.swift) | Mach kernel `TASK_THREAD_TIMES_INFO` / `TASK_VM_INFO` sampler, actuator health metrics & snapshot builder |
| [`Sources/Updater/VibeUpdater.swift`](Sources/Updater/VibeUpdater.swift) | Single-flight `4.5 s` / `5.0 s` check + `60 s` download GitHub updater with `CryptoKit` SHA-256 & `codesign` |
| [`Sources/App/`](Sources/App) | `VibePADAppMain.swift` (`NSStatusItem` + `PeaceIconAnimator`) & `VibeController.swift` state coordinator |
| [`Sources/UI/`](Sources/UI) | `VibePopoverView`, `VibeStudioView`, `VibeTelemetryView` & `HardwareThemeComponents` (`Liquid Glass` / `A25X`) |
| [`Tests/`](Tests) & [`test.sh`](test.sh) | `Phase1DSPTests`, `Phase2EngineTests`, `Phase3SystemsTests` + 6-Tier Swift 6 / TSan / 100k Fuzzing runner |
| [`Resources/Fonts/`](Resources/Fonts) & [`scripts/`](scripts) | Bundled SIL OFL `Exo 2` + `Saira Condensed` fonts, `ensure_local_signer.sh` & `train_vibe_intelligence.swift` |

</details>

---

## Compatibility, Safety & 6-Tier QA

### Supported Macs & Hardware

| Hardware / OS | Status | Details |
|---|---|---|
| **Apple Silicon & Intel Macs (`macOS 14.2+`)** | ✅ Supported | Universal (`arm64` + `x86_64`) binary compiled under Swift 6 `-strict-concurrency=complete` |
| **MacBook Force Touch Trackpad (2015+)** | ✅ Supported | Full `VibeEngine` presets, Draw 2.0, 18 Mac Haptics, 4-finger tap & Actuator Self-Test |
| **Magic Trackpad 2 or newer** | ✅ Supported | Active-trackpad routing & sensor-normalized Draw 2.0 pressure |
| **MacBook Backlit Keyboard** | ✅ Supported | Native `CoreBrightness.framework` (`KeyboardBrightnessClient`) control with verified ALS hand-back |
| **Bluetooth / AirPods Audio** | ✅ Phase-Synced | Automatic `Vibe Link` 64-slot delay compensation (`130 ms` baseline + HAL + `-50…+100 ms` trim) |
| **Mac App Store** | ⚠️ Direct Download | Distributed directly on GitHub because MAS sandboxing restricts `MultitouchSupport` & `CoreBrightness` |

### Hardware, Optical & Verification Guarantees

| Protection / Gate | Hard Specification | Why It Matters |
|---|---|---|
| **Taptic Engine Ceiling** | `hardMaxLevel ≤ 0.90` (`Lyrics ≤ 0.48`) + Soft-Knee (`0.78→0.90`) | Preserves full kick punch without ever overdriving the Force Touch actuator |
| **Normalized CF Waveforms** | Multi-tone amplitudes sum to `1.0`; `3.0–40.0 ms` pulses | Prevents driver stalling and keeps normal clicks & drags razor-sharp |
| **Safe Frequency Windows** | `60–215 Hz` tactile/Draw/Mac Haptics; `≤ 2,420 Hz` Velvet Voice | Deep physical bass feel with zero high-frequency buzz or chassis rattle |
| **Zero-Wear Keyboard Fades** | `commit: false` + `~55%` XPC coalescing + `ABSuspend == 0` readback | Zero SSD/NVRAM wear and guaranteed macOS Auto-Brightness restoration |
| **Strict `isFinite` & Hostile-JSON Guards** | Every DSP, TinyML, haptic, light & `.vibepad` value sanitized | Hardware APIs are never fed `NaN`, `Inf`, or out-of-range parameters |
| **6-Tier Zero-Mercy QA (`./test.sh`)** | Swift 6 `-warnings-as-errors`, `-sanitize=thread` (TSan), 100k fuzzing, 8-thread sleep/wake torture, 50k RSS soak | Verified `0` data races, `0` lock inversions, `0` `usleep()` calls, and stable `≤ 24 MB` RSS footprint |

---

## FAQ

<details>
<summary><b>Is VibePAD V5 safe to leave running all day on my MacBook?</b></summary>
<br>
Yes. Trackpad waveforms are strictly soft-knee limited below <code>0.90</code> of normal click strength (<code>≤ 0.48</code> for vocals), pause automatically during clicks/drags or <code>.critical</code> thermal states, and drop to <code>0.0%</code> CPU after <code>~2.5 s</code> of silence. Keyboard lighting uses volatile <code>commit: false</code> fades (zero SSD/NVRAM writes) with ~55% XPC coalescing and verified native Ambient Light Sensor restoration (<code>KeyboardBacklightABSuspend == 0</code>). You can even verify your actuator live anytime with the 1-tap <b>Actuator Self-Test</b> in the <b>Telemetry</b> tab.
</details>

<details>
<summary><b>Does VibePAD stay in sync when I listen on AirPods or Bluetooth headphones?</b></summary>
<br>
Yes — new in V5, <b>Vibe Link</b> automatically detects Bluetooth audio routes and delays both trackpad haptics and keyboard lighting through a 64-slot ring buffer (CoreAudio HAL latency + calibrated <code>130 ms</code> wireless baseline), with a per-device <code>-50…+100 ms</code> fine-tune slider in the Right-Click menu.
</details>

<details>
<summary><b>Why does macOS ask for "System Audio Recording Only" permission?</b></summary>
<br>
macOS 14.2+ provides built-in CoreAudio Process Taps (<code>CATapDescription</code>) so apps can react to playing audio without third-party kernel/audio drivers like BlackHole. Apple titles that system prompt "System Audio Recording", even though VibePAD only computes live spectral envelopes in RAM and immediately overwrites every ring-buffer slice.
</details>

<details>
<summary><b>How do updates work?</b></summary>
<br>
Click the circular refresh button in the bottom-right corner of the popover. <code>VibeUpdater</code> runs a snappy <code>4.5 s</code> (<code>5.0 s</code> hard-deadline) release check against GitHub, verifies the new archive's SHA-256 hash against <code>SHA256SUMS.txt</code> via <code>CryptoKit</code> plus <code>codesign --verify --deep --strict</code>, cleanly restores your keyboard ALS state, swaps <code>VibePAD.app</code> atomically, and relaunches.
</details>

---

## Version Milestones

| Version | Status | Milestone | Key Additions | Key Refinements | Retired / Replaced |
|---|---|---|---|---|---|
| **[V1 (`1.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v1.0.0)** | Legacy | Initial Force Touch Music Surface | Driverless macOS 14.2+ `CATapDescription` capture, 2048-pt `vDSP` FFT, `MultitouchSupport` bridge, 6 presets, Draw mode, 3 themes, Velvet Fade-In, 4-Finger Tap, Auto-Pause (`Call`, `Low Power`, `Headphones Only`), Auto-Sleep, `⌥⇧V` hotkey, Launch at Login | Replaced `nospeaker` speech synthesis with live system audio capture & low-frequency tactile synthesis | Virtual audio driver requirement (no BlackHole / kexts) |
| **[V2 (`2.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v2.0.0)** | Legacy | Process Isolation, Ringtone Sync & Deep Vocal DSP | **App Focus** (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`), **Ringtone Vibration Sync**, `Micro-Clicks` Draw texture, inline bubble dropdowns | `21.3 ms` phoneme window, Wiener Mid/Side isolation, 512-pt Boersma/Comb `f0`, Order-14 LPC `F1 < F2 < F3`, pitch-synchronous OLA | Global-only audio capture limitation when focusing a single app |
| **[V3 (`3.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v3.0.0)** | Legacy | Cinema Mode, Velvet Voice, 4 Draw Textures & Mac Haptics | **Cinema** preset (dialog suppression + `< 78 Hz` LFE), `Strings` & `Elastic` silent Draw textures, **Mac Haptics** (`Volume`, `Mute`, `Brightness`, `Space Swipe`, `App Switch`), per-app Feel preset memory | Re-engineered `Lyrics` into rattle-free **Velvet Voice** (`≤ 0.48` ceiling, `F1+F2 ≤ 2,320 Hz`, `24 ms` tongue-slew, `1.36×` FOF OLA); seamless background Fade-In & Ringtone Sync | Standalone `Rhythm` preset (merged into `Rhythm + Bass`); harsh `F3` (`≤ 4.2 kHz`) & `2.6–8.2 kHz` sibilance bursts; extra Fade-In / Ringtone UI toggles |
| **[V4 (`4.0.0`, Build 15)](https://github.com/swaypeak/VibePAD/releases/tag/v4.0.0)** | Legacy | Dual-Engine Tactile + Keyboard Optical Architecture | **`VibeLightEngine`** (`CoreBrightness`, 4 modes, 1:1 `MAC SYNC`, `Keep Soft Base Glow`, native ALS hand-back, zero-write sleep/wake recovery), **`Trackpad` · `Keyboard Lighting`** switcher, single-pass 100 Hz shared DSP, **Drop-Bloom (`1.18×`)**, **Live Mic + Clap Ripples**, dedicated **Mac Haptics meter & slider**, shared **App Focus**, dual **4-Finger Tap + 4-step cycle**, First-Time Setup, **`VibeUpdater`**, V4 icon | Renamed `HapticEngine.swift` → `VibeEngine.swift`; direct-CF hot path; Swift 6 strict-concurrency clean; restored V1 kick punch & weight | `HapticEngine.swift`; independent keyboard brightness scaling; trackpad clicks on Keyboard Lighting UI actions; `!isDrawMode` block on Mac Haptics; idle/wake `CoreBrightness` writes |
| **[V5 (`5.0.0`)](https://github.com/swaypeak/VibePAD/releases/tag/v5.0.0)** | **Current** | Modular Flagship: `Vibe Intelligence`, `Vibe Link`, `Vibe Studio`, Live `Telemetry` & True `Liquid Glass` | **`Vibe Intelligence`** (`12→24→16→6` `< 4 KB` `vDSP` TinyML MLP), **`Vibe Link`** (64-slot Bluetooth/AirPods `DelayCompensator`, `400 ms` Velvet Fade & Drop Lock), **`Vibe Studio`** (live scope, 3 starter rigs, `"Base From ▾"`, `122 BPM` `Test Beat`, `HOLD A/B`, `.vibepad` sharing), **`Telemetry` Tab** (live `Canvas` graphs, Mach CPU/RAM/thermal, latency split, **`Actuator Self-Test`**, event micro-log, 1-click `Snapshot`), **`Cinema Glow`** & **`Auto Scene`** lighting (`2×3` grid), **Draw 2.0** (`Drum Pads` & `Ripple`), **`11` new `Mac Haptics` events + `Events ▾` filter**, scoped **`A25X Black Studio`** theme (`Exo 2` + `Saira Condensed`), true single-pass `.clear` **`Liquid Glass`**, 6-Tier `./test.sh` QA & persistent TCC signing | Modularized `Sources/{Core,Audio,Trackpad,Lighting,Monitors,Studio,Telemetry,Updater,App,UI}`; resolved all 19 V4 audit bugs (`VE-1..6`, `VL-1..5`, `AA-1..4`, `VP-1..5`), `512-pt` sub-bass aliasing & inter-beat AGC pumping; zero `usleep()`, reusable CF templates, Side-FFT elision, `~55%` XPC coalescing, `4.5 s`/`5.0 s` updater timeout & `0.0%` idle CPU | Replaced `Strings` Draw texture with 2-stage 808/Snare `Drum Pads`; replaced prototype `VibeGames` module with the dedicated **`Telemetry`** console; removed stacked `.regular` frosted blur on `Liquid Glass` and slow `15–120 s` update check timeouts |

For the complete engineering breakdown from `V1.0.0` through `V5.0.0`, see **[`V1_TO_V5_RELEASE_NOTES.md`](V1_TO_V5_RELEASE_NOTES.md)**.

---

## Credits

Created by **SwayPeak**. Started from [`os6/nospeaker`](https://github.com/os6/nospeaker)'s `MultitouchSupport.framework` haptic bridge (by **os6** & **shiwang**), and evolved into SwayPeak's modular Swift 6 acoustic, TinyML, tactile, and `CoreBrightness` optical studio.

## License and Attribution

| Component | License | Attribution Requirement |
|---|---|---|
| **VibePAD** source & releases | [MIT License](LICENSE) (`Copyright (c) 2026 SwayPeak`) | Include the copyright and permission notice in copies or substantial portions of the Software |
| Adapted `MultitouchSupport` bridge | [MIT License](LICENSE) (`Copyright (c) 2026 Cody Collier`, [`os6/nospeaker`](https://github.com/os6/nospeaker)) | Keep the upstream copyright and permission notice alongside VibePAD's |
| Bundled `A25X Black Studio` fonts (`Exo 2`, `Saira Condensed`) | SIL Open Font License 1.1 (`Resources/Fonts/`) | Scoped exclusively to the `A25X Black Studio` theme under SIL OFL 1.1 |

<p align="center">
  <sub>© 2026 SwayPeak. Not affiliated with Apple Inc. MacBook, Force Touch, AirPods, and CoreAudio are trademarks of Apple Inc.</sub>
</p>
