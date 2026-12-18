# VibePAD — Complete Evolution & Release Notes (`V1.0.0` → `V5.0.0`)

> **Pure Swift · Zero Third-Party Dependencies · Universal (`arm64` + `x86_64`) · macOS `14.2+` · Swift 6 Strict Concurrency (`0` warnings / `0` errors)**
> **Note:** `V1`, `V2`, `V3`, and `V4` are preserved in full below as **Legacy** versions. **`V5 (5.0.0)`** is the current flagship release.

---

## 1. Quick Summary Matrix (`V1` Legacy → `V5` Current)

| Version | Status | Milestone | Key Addons | Key Changes / Refactors | Key Removals / Replacements |
|---|---|---|---|---|---|
| **V1 (`1.0.0`)** | **Legacy** | Initial Force Touch Music Surface | CoreAudio Process Tap (`CATapDescription`), 2048-pt `vDSP` FFT, `HapticEngine` (`MultitouchSupport`), 6 presets (`Bass Only`, `Rhythm`, `Rhythm + Bass`, `Lyrics`, `Full Song`, `Subtle`), Draw mode, 3 themes, Velvet Fade-In, 4-Finger Tap, Auto-Pause (`Call`, `Low Power`, `Headphones Only`), Auto-Sleep, `⌥⇧V` hotkey, `SMAppService` Launch at Login | Replaced upstream `nospeaker` speech synthesis with live driverless macOS 14.2+ audio capture & low-frequency tactile synthesis | Virtual audio driver requirement (no BlackHole / kexts needed) |
| **V2 (`2.0.0`)** | **Legacy** | Process Isolation, Ringtone Sync & Deep Vocal DSP | **App Focus** (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`), **Ringtone Vibration Sync** (`RingtoneMonitor`), **2nd Draw Texture** (`Micro-Clicks`), Apple-style inline bubble dropdowns | Upgraded `Lyrics` & `Full Song` to `21.3 ms` phoneme window, Wiener Mid/Side isolation, 512-pt Boersma/Comb `f0`, Order-14 LPC `F1 < F2 < F3`, pitch-synchronous OLA | Global-only audio capture limitation when focusing a single media app |
| **V3 (`3.0.0`)** | **Legacy** | Cinema Mode, Velvet Voice, 4 Draw Textures & Mac Haptics | **Cinema** preset (dialog suppression + `< 78 Hz` LFE), **Strings** & **Elastic** silent Draw textures (4 total), **Mac Haptics** (`Volume`, `Mute`, `Brightness`, `Space Swipe`, `App Switch`), per-app Feel preset memory | Re-engineered `Lyrics` into rattle-free **Velvet Voice** (`≤ 0.48` ceiling, `F1+F2 ≤ 2,320 Hz`, `24 ms` tongue-slew, `1.36×` FOF OLA); made Velvet Fade-In & Ringtone Sync seamless background features | Standalone **`Rhythm`** preset (merged into `Rhythm + Bass` to make room for `Cinema`); harsh `F3` (`≤ 4.2 kHz`) & `2.6–8.2 kHz` sibilance bursts; extra menu toggles for Fade-In / Ringtone Sync |
| **V4 (`4.0.0`, Build 15)** | **Legacy** | Dual-Engine Tactile + Keyboard Optical Architecture | **`VibeLightEngine`** (`CoreBrightness` keyboard backlight, 4 modes, 1:1 `MAC SYNC` slider, `Keep Soft Base Glow`, full native macOS ALS hand-back, zero-write sleep/wake recovery), **`Trackpad` · `Keyboard Lighting`** section switcher, **Single-Pass 100 Hz Shared DSP**, **Drop-Bloom (`1.18×`)**, **Live Mic + Clap Ripples**, dedicated **Mac Haptics 14-bar meter & slider** (active even during Draw), **Shared App Focus** across both engines, **Dual 4-Finger Tap toggles + 4-step cycle**, **First-Time-Only Setup** (`I'll learn it myself` skip), **`VibeUpdater`** SHA-256 self-updater, new monochrome **V4 App Icon** | Renamed `HapticEngine.swift` → **`VibeEngine.swift`**; direct-CF hot-path actuation; Swift 6 `-strict-concurrency=complete -warnings-as-errors` clean across `arm64` + `x86_64`; shortened credits footer (`V4 · Created by SwayPeak · Built off nospeaker`) | **`HapticEngine.swift`** (replaced by `VibeEngine.swift`); independent/unconjoined keyboard brightness scaling; trackpad confirmation clicks on Keyboard Lighting UI actions; `!isDrawMode` block on Mac Haptics; gratuitous `CoreBrightness` `commit: false` writes on display sleep/wake |
| **V5 (`5.0.0`)** | **Current** | Modular Flagship: `Vibe Intelligence`, `Vibe Link`, `Vibe Studio`, Live `Telemetry` & True `Liquid Glass` | **`Vibe Intelligence`** (embedded `12→24→16→6` `< 4 KB` `vDSP` TinyML MLP), **`Vibe Link`** (64-slot Bluetooth/AirPods `DelayCompensator`, phase-locked `400 ms` Velvet Fade & Drop Lock), **`Vibe Studio`** (live scope, 3 starter rigs, `"Base From ▾"`, zero-audio `Test Beat`, `HOLD A/B`, `.vibepad` sharing), **`Telemetry` Tab** (live engine graphs, Mach CPU/RAM/thermal footprint, pipeline latency split, Trackpad Health & 1-tap **`Actuator Self-Test`**, event micro-log, 1-click Debug Snapshot), **`Cinema Glow`** & **`Auto Scene`** lighting (`2×3` grid), **Draw 2.0** (`Drum Pads` & `Ripple`), **`11` new `Mac Haptics` events + `Events ▾` filter** (Knurled Steel Scroller, Screen-Edge Rubber Bumper), **Scoped `A25X Black Studio`** theme (`Exo 2` + `Saira Condensed`), **True single-pass `Liquid Glass`** (`NSGlassEffectView.style = .clear`), persistent TCC signing | Modularized `Sources/{Core,Audio,Trackpad,Lighting,Monitors,Studio,Telemetry,Updater,App,UI}`; fixed all 19 V4 audit bugs (`VE-1..6`, `VL-1..5`, `AA-1..4`, `VP-1..5`), 512-FFT sub-bass aliasing, and inter-beat AGC pumping; restored V4 micro-click smoothness & critical damping while keeping full haptic intensity (`≤ 0.90`) + V5 DSP precision; tightened Update button spinner & `4.5 s` / `5.0 s` check timeout; zero blocking `usleep()` calls, reusable CF templates, Side-FFT elision, XPC coalescing & `0.0%` idle CPU | Replaced `Strings` Draw texture with `Drum Pads`; replaced prototype `VibeGames` module with the dedicated **`Telemetry`** live debug & diagnostics tab; eliminated stacked matte frosted `.regular` blur on `Liquid Glass` and slow `15–120 s` Update check hangs |

---

## 2. What's New in V5 (`v5.0.0` — Current Flagship Release)

VibePAD V5 is a complete modular architecture evolution (`Sources/{Core,Audio,Trackpad,Lighting,Monitors,Studio,Telemetry,Updater,App,UI}`) combining audio-engineering DSP precision, flagship macOS UI craft, live hardware diagnostics, and minimal CPU / RAM / battery / actuator-wear overhead — **while keeping full Force Touch haptic punch and intensity intact** (`<= 0.90`, `Lyrics <= 0.48`).

### 2.1 `Vibe Intelligence` (Embedded TinyML) & `Vibe Link`
- **`Vibe Intelligence` (`Sources/Core/VibeIntelligence.swift`):**
  - Embedded **`12 → 24 → 16 → 6` zero-allocation `vDSP` TinyML MLP** (`814` floats = `3,256` bytes `< 4 KB` frozen weights, offline-trained to `99.83%` validation / `98.83%` held-out accuracy across synthetic & acoustic scenes).
  - Runs at `10 Hz` (`< 2 µs` / `< 0.01%` CPU, zero GPU or Apple Neural Engine wakeups) with `~350 ms` continuous-time hysteresis smoothing, `< 1 KB` bounded local preference learner (`±0.12`), and strict genre-isolation anti-interference rules (Rock/Metal, Orchestral, Jazz/Funk, Phonk/Dubstep, Amapiano, Ambient).
  - Exports real-time class, softmax confidence `%`, microsecond inference latency, and inference count to the `Telemetry` tab.
- **`Vibe Link` (`Sources/Core/VibeLink.swift`):**
  - Shared single-clock synchronization coordinator aligning `VibeEngine` and `VibeLightEngine`:
    - **Auto Bluetooth / AirPods Latency Sync:** `64`-slot zero-allocation `DelayCompensator` ring buffer combining CoreAudio HAL latency + calibrated `130 ms` Bluetooth baseline + per-device UID `-50...+100 ms` fine-tune in the Right-Click menu (automatically bypassed at `0 ms` in `Live Mic` and `Ringtone Sync`).
    - **Unified `400 ms` Velvet Fade-In**, **Pre-Drop Breath → Drop-Bloom detonation lock**, **Predictive Sub-Tick Downbeat Alignment** (`beatConfidence > 0.75`), **Track-Skip / Automix `80 ms` fast-AGC & `45 ms` de-click**, **Taptic-to-Mic `22 ms` chassis self-echo cancellation**, and **Draw 2.0 / 4-Finger Tap → Keyboard Light flash bridge**.

### 2.2 New `Telemetry` Tab — Creative Live Debug & Hardware Health Console (Replaces `VibeGames`)
Cleanly removes the `VibeGames` module (zero dead menu links, zero background timers) and replaces it with a dedicated **`Telemetry`** tab driven **100% by real live app and macOS kernel telemetry** (zero fake or hardcoded numbers) with **strict `0.0%` idle CPU teardown** the instant the Telemetry tab or popover closes:
- **Core Engine Live Graphs & Meters:**
  - **Vibe Intelligence:** Live TinyML scene classification badge, softmax confidence bar (`%`), and real inference time (`µs`).
  - **Vibe Link:** Live audio route (`Wired` / `BT Sync`), active delay (`+ms`), 64-slot ring occupancy, Velvet Fade gain (`%`), and `#107` self-echo blanking status.
  - **Lighting Engine:** Real-time rolling brightness/modulation `Canvas` curve, live `CoreBrightness` XPC sync rate (`Hz`), hardware-interpolated coalescing savings (`%`), and XPC write time (`ms`).
  - **Haptics Engine:** Real-time rolling actuation latency `Canvas` sparkline, measured pulse cadence (`Hz`), live motor pitch (`Hz`), and compute latency (`ms`).
  - **Audio Analyzer:** Live voice-separation meters (`SUB`, `KICK`, `RHY`, `VOC`), average DSP compute load (`ms`), sample rate (`kHz`), tracked `808 Hz`, bass centroid, and locked `BPM`.
- **Trackpad Health & Actuator Diagnostics (Real Hardware Metrics):**
  - Tracks live Force Touch actuator consistency (`%` + `±ms` timing jitter), dropped/skipped haptic frames (hardware errors + ducked skips), continuous duty-cycle load (`%`), session pulse counter, and live macOS `ProcessInfo.thermalState`.
  - **1-Tap `Actuator Self-Test`:** Fires a non-blocking, hardware-safe calibrated **Low (`72 Hz`) → Medium (`128 Hz`) → High (`186 Hz`)** sweep on your physical Force Touch trackpad (`<= 0.90`, zero `usleep`) with live sweep progress and real measured average latency & pass/fail diagnostics.
- **Creative Debug Extras:**
  - **End-to-End Pipeline Latency Breakdown:** Proportional visual segmented split across **Audio Capture** (`ms`) → **DSP + TinyML** (`ms`) → **Haptic / Light Trigger** (`ms`).
  - **Live Event Micro-Log:** Streams real fired triggers (`KICK`, `SNARE`, `DROP`, `VOCAL`, `CLAP`, `LFE`, `MAC`, `FLASH`, `SWEEP`) with active engine tag and exact `ms` latency.
  - **Live Footprint Strip + 1-Click `Copy Snapshot`:** Real Mach kernel `CPU %` (`TASK_THREAD_TIMES_INFO` + `MACH_TASK_BASIC_INFO`), real Activity Monitor `RAM MB` (`TASK_VM_INFO.phys_footprint`), live `Thermal State`, and a 1-click **`Snapshot`** button copying a full structured diagnostic report to the clipboard.

### 2.3 Audio, Haptics & Lighting Refinements (V4 Smoothness + V5 Precision)
- **V4 Micro-Click Smoothness + Full Haptic Intensity Preserved:**
  - Fixed `512`-pt fast-FFT sub-bass aliasing (eliminating false double/triple kicks on clean 808 beats) and eliminated inter-beat AGC pumping between kicks.
  - Locked in V4's crisp, critically damped transient spacing and zero tail-buzz smoothness across all 6 Feel presets (`Bass Only`, `Rhythm + Bass`, `Cinema`, `Lyrics`, `Full Song`, `Subtle`) while keeping full trackpad punch and V5's deeper audio refinement under the hood.
  - All 19 V4 audit bugs resolved (`VE-1..6`, `VL-1..5`, `AA-1..4`, `VP-1..5`): stuck click-ducking recovery, sleep/wake motor re-anchoring, Draw Elastic generation guards, staggered 4-finger tap recognition, `Full Song` chorus snare lock, zero sleep-write XPC leaks, F5/F6 external arbitration, `1/64` step echo tolerance, `96/192 kHz` DAC box decimation, `Int16/Int32` mic decoding, and screen-safe popover scrolling with zero header clipping.
- **Draw Mode 2.0 (`60–215 Hz`, Active-Trackpad Routing):**
  - `< 1 ms` event-driven `125 Hz` Multitouch actuation with `250 ms` `0%` CPU idle auto-sleep, sensor-normalized pressure across MacBook & external Magic Trackpads, isolated 2-stage 808 Kick / Snare voice chains for **`Drum Pads`** (replacing `Strings`), and 5-ring critically damped concentric waves for **`Ripple`**, plus `Vibe Link` keyboard key flashes.
- **Keyboard Lighting `2×3` Grid (`VibeLightEngine`):**
  - Adds **`Cinema Glow`** (LFE rumble with calm dialogue) and **`Auto Scene`** (smart verse-to-drop morphing) alongside `Music Glow`, `Beat Pulse`, `Vocal Glow`, and `Calm Breath` — with Scene-Aware Headroom, Zero-Lag Transient Snap, Vocal Vibrato Shimmer, High-BPM (`> 145 BPM`) Anti-Flicker Eye Comfort, and verified native macOS ALS hand-back (`KeyboardBacklightABSuspend == 0`).
- **Live Mic V5:** Continuous minimum-statistics room-floor tracking, `22 ms` Taptic self-echo blanking, inline **`Music & Claps` / `Voice & Everything`** filter bubble, and **AirPods Stereo Protection** (prefers built-in Mac mic when Bluetooth headphones are active).

### 2.4 `Vibe Studio` — Audiophile Developer Workspace & Custom Reactive Rigs
- **Live Engine Scope & 7-Slider Custom Rig Editor:** Keeps full audiophile technical depth (`Sub Weight`, `Snap Weight`, `Vocal Weight`, `Drop Boost`, `Pitch Bias Hz`, `Light Floor`, `Light Contrast Gamma`) with zero-stutter deferred persistence on 120 Hz drags.
- **Signature Rigs & Workflow Tools:** Ships with 3 starter rigs (`808 Earthquake`, `Crispy Vinyl Pocket`, `Late-Night Desk Whisper`), **`"Base From ▾"`** built-in preset cloner, off-main zero-audio **`Test Beat`** (`122 BPM` synthesizer with zero Swift 6 actor traps), press-and-hold **`HOLD A/B`** baseline compare, and hostile-JSON-safe **`.vibepad`** Copy / Paste / Export / Finder double-click sharing.

### 2.5 True `Liquid Glass`, Scoped `A25X Black Studio`, Expanded `Mac Haptics` & Update Spinner Fix
- **True macOS `Liquid Glass` (Not Frosted Glass):**
  - Directly configures `NSPopoverFrame`'s native macOS 26+ `NSGlassEffectView` to `.clear` (single-pass authentic optical lens with crisp desktop wallpaper light & color pass-through — removing the stacked `.regular` matte frosted blur layers), paired with translucent specular membranes, directional prismatic edge rims, and crisp high-contrast text over any wallpaper. `Clear Glass` retains `.regular` frosted glass so the two glass themes stay unmistakably distinct.
- **Strictly Scoped `A25X Black Studio` Theme & V4 Typography Preservation:**
  - Bundled SIL OFL **`Exo 2`** + **`Saira Condensed`** hardware fonts, `1 px` corner reticles, 3-LED signal stack, and `#060607` OLED palette are scoped **exclusively** to the `A25X Black Studio` theme. All 4 standard themes (`Black & White`, `Clear Glass`, `System Accent`, `Liquid Glass`) preserve V4's crisp, grounded native Apple SF Pro / SF Mono typography.
- **Horizontal Scrolling 4-Tab Bar & Native Checkmarks:**
  - Smooth horizontal `ScrollView` with `ScrollViewReader` auto-scroll ensures `Vibe Haptics`, `Vibe Light`, `Vibe Studio`, and `Telemetry` fit with zero truncation or clipping, while all dropdown menus (`Draw`, `App Focus`, `Live Mic`, `Events ▾`) show native macOS checkmarks.
- **`11` New Zero-Polling `Mac Haptics` Events + `Events ▾` Category Filter:**
  - Adds **Knurled Steel Scroller Detent (`SCROLL`)**, **Screen-Edge Rubber Bumper (`EDGE`)**, **Charger (`PWR`)**, **Low-Battery `20%`/`10%` (`BATT`)**, **Gapless-Aware Track Skip (`TRACK`)**, **Play/Pause (`PLAY`)**, **AirPods/Headphones Connect (`AUDIO`)**, **External Monitor Dock (`DISP`)**, **Removable Volume Mount/Eject (`DRIVE`)**, **Dark/Light Flip (`THEME`)**, and **Lid-Open Wake Pulse (`WAKE`)**, plus **Palm-Cool Thermal Guard** (`.critical` only).
- **Update Button Spinner & Fast Timeout Fix:**
  - Splits `VibeUpdater` into a crisp **`4.5 s` request / `5.0 s` hard-deadline** metadata check session (separate from the `60 s` download session) and keys `UpdaterCornerControl`'s icon by `status.isBusy` with a snappy `0.58 s` rotation so pressing Update resolves quickly and halts cleanly on the exact frame completion arrives.
- **Minimal CPU, RAM, Battery & Low-Wear Efficiency Architecture:**
  - Zero blocking `usleep()` calls anywhere in `Sources/`, pre-allocated reusable CoreFoundation actuation templates, conditional Side-FFT elision (`Bass Only`, `Subtle`, `Beat Pulse`), `0%` CPU vocal semaphore parking, hardware-interpolated `CoreBrightness` XPC coalescing, occlusion-paused menu bar icon animation, `0.0%` idle CPU Telemetry teardown, and persistent `VibePAD Local Signer` TCC signing + automatic V4 → V5 settings/onboarding migration.

---

## 3. Legacy Version-by-Version Breakdown (`V1` → `V4` — Full Unmodified Archive)

### [Legacy] V1 (`v1.0.0`) — Tactile Trackpad Foundation
- **Added:**
  - Driverless system audio capture on macOS 14.2+ via CoreAudio Process Taps (`CATapDescription`).
  - Zero-allocation stereo Mid/Side ring buffer and `Accelerate`/`vDSP` 2048-point FFT analyzer (`AudioAnalyzer.swift`).
  - Dynamic `MultitouchSupport.framework` (`MTActuator*`) Force Touch bridge (`HapticEngine.swift`) with `hardMaxLevel ≤ 0.90` and normalized multi-tone waveforms (`60–215 Hz` tactile band; `≤ 1,400 Hz` early vocal formants).
  - **6 Feel Presets:** `Bass Only`, `Rhythm`, `Rhythm + Bass`, `Lyrics`, `Full Song`, `Subtle`.
  - **Multi-Finger Draw Mode:** Up to 10 simultaneous fingers with velocity-sensitive grain-to-glide response.
  - **UI & Automation:** Animated peace-sign menu bar template icon (`PeaceIconAnimator`), 3 live themes (`Black & White`, `Clear`, `Accent Matching`), perceptual intensity curve (`u^0.66`), Velvet Fade-In (`~350 ms`), 4-Finger Tap pause/resume, event-driven auto-pause (`On a Call`, `Low Power Mode`, `Headphones Only`), Auto-Sleep on Silence (`~2.5 s` below `-58 dBFS`), click/drag auto-ducking, `⌥⇧V` Carbon global hotkey, and `SMAppService.mainApp` Launch at Login.

---

### [Legacy] V2 (`v2.0.0`) — App Focus, Ringtone Sync & Articulatory Vocal Tracking
- **Added:**
  - **App Focus (`Playing Now`, `Apple Music`, `Spotify`, `YouTube`):** Per-process `CATapDescription(stereoMixdownOfProcesses:)` isolating the selected media app, blocking system notification chimes, and tearing down the tap for `0%` CPU when paused.
  - **Ringtone Vibration Sync (`RingtoneMonitor`):** Event-driven CoreAudio process listener (`kAudioHardwarePropertyProcessObjectList`) detecting incoming calls across FaceTime, iPhone Continuity, Zoom, Discord, WhatsApp, Teams, and Slack, vibrating 1:1 with the ringtone.
  - **Draw Textures (2 Modes):** Added `Micro-Clicks` (discrete physical-travel detent ticks) alongside `Regular` in an inline Apple-style bubble selector.
- **Changed:**
  - **Deep Vocal DSP (`Lyrics` & `Full Song`):** Introduced `21.3 ms` (1024-pt) phoneme analysis window, Wiener stereo Mid/Side center isolation, 512-pt Boersma Hann-normalized autocorrelation + harmonic-minus-valley comb `f0` pitch tracker, 12 kHz Order-14 LPC + Harmonic-Comb ordered formants (`F1 < F2 < F3`), 3-frame onset-reset median filtering, and pitch-synchronous glottal overlap-add.

---

### [Legacy] V3 (`v3.0.0`) — Cinema Mode, Velvet Voice, 4 Silent Draw Textures & Mac Haptics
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

### [Legacy] V4 (`v4.0.0`, Build 15 — Definitive Legacy Dual-Engine Release)

#### What Was Added in V4 (Legacy)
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

#### What Was Changed / Refactored in V4 (Legacy)
- **`HapticEngine.swift` → `VibeEngine.swift`:** Renamed class and file to `VibeEngine`, optimized hot-path actuation with direct CoreFoundation dictionaries, and enforced finite/clamp sanitization (`vibeSanitizeFloat` / `vibeSanitizeDouble`) across every DSP, haptic, and lighting boundary.
- **Swift 6 Strict Concurrency:** Entire codebase (`VibeEngine.swift`, `VibeLightEngine.swift`, `AudioAnalyzer.swift`, `VibeUpdater.swift`, `VibePADApp.swift`) compiles with **0 warnings and 0 errors** under `-swift-version 6 -strict-concurrency=complete -warnings-as-errors` for both `arm64-apple-macos14.2` and `x86_64-apple-macos14.2`.
- **Concise Credits Footer:** Updated bottom-left footer to **`V4 · Created by SwayPeak · Built off nospeaker`**, with full `os6` & `shiwang` upstream attribution and V1→V4 engine architecture details inside the expandable `About` card and `LICENSE`.
- **`Info.plist`:** Added `NSMicrophoneUsageDescription` for optional Live Mic mode; set `CFBundleShortVersionString = 4.0.0`, `CFBundleVersion = 15`.
- **V1 Kick Punch & Weight Restored (Build 15):** Tuned `VibeEngine` pulse durations (`14.0–18.5 ms`), restored `0.90` ceiling on `Bass Only` / `Rhythm + Bass` (`0.86` on `Full Song`), restored `44 ms` kick decay + full pitch-drop phase reset, and scaled `AudioAnalyzer` `kickDelta`/`rhythmDelta` onset thresholds (`0.088`/`0.082`) for the 100 Hz (`10 ms`) step — zero extra CPU, RAM, or battery overhead, strictly within all hardware safety invariants (`<= 0.90`, `Lyrics <= 0.48`).

#### What Was Removed in V4 (Legacy)
- **Removed `HapticEngine.swift`:** Superseded by `VibeEngine.swift`.
- **Removed Independent Keyboard Brightness Scaling:** Replaced with 1:1 conjoined `MAC SYNC` hardware brightness control so VibePAD never desynchronizes from macOS's native brightness meter.
- **Removed Trackpad Haptic Clicks on Keyboard Lighting Controls (Build 10):** Toggling Keyboard Lighting or switching lighting modes no longer fires clicks on the trackpad.
- **Removed `!self.isDrawMode` Gate on Mac Haptics (Build 14):** Mac Haptics now remains active while Draw Mode is on.
- **Removed Idle/Wake `CoreBrightness` `commit: false` Writes (Builds 12–13):** Eliminated post-sleep/display-wake writes that previously prevented macOS from waking the keyboard backlight out of Idle Dim.

#### Legacy V4 (Build 15) Archived Release Assets (Untouched in `V4/`)
- `V4/VibePAD-v4.0.0.dmg` — **SHA-256:** `2812b3367636ac4809feffedbbdfc110a6de932ae37a0bf322e25f6a10218d19`
- `V4/VibePAD-v4.0.0.zip` — **SHA-256:** `9b8954f707fc456e7aba1c19d4600b120224e57b93d8da61e07ac10be203fac8`
- `V4/SHA256SUMS.txt` (matches both archives; `V1/`–`V4/` remain strictly untouched).
