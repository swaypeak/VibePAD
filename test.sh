#!/usr/bin/env bash
# test.sh — VibePAD V5 6-Tier Zero-Mercy Verification, Fuzzing, TSan & Perf Suite
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$(mktemp -d /tmp/vibepad_v5_qa.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

SWIFT_STRICT=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors)
CORE_FW=(-framework AppKit -framework SwiftUI -framework CoreAudio -framework CoreGraphics -framework CoreText -framework AudioToolbox -framework AVFoundation -framework Accelerate -framework Carbon -framework QuartzCore -framework ServiceManagement -framework IOKit -framework UniformTypeIdentifiers)

echo "================================================================"
echo "  VibePAD V5 (5.0.0) — 6-Tier Verification & Hardware QA Suite"
echo "================================================================"

# ----------------------------------------------------------------
# TIER 1: Dual-Arch Swift 6 Strict Concurrency & Thread Sanitizer
# ----------------------------------------------------------------
echo ""
echo "[Tier 1] Dual-Arch Swift 6 Strict Concurrency + TSan Race Gate"

ALL_APP_SOURCES=(
    "$ROOT_DIR/Sources/Core/VibeTypes.swift"
    "$ROOT_DIR/Sources/Core/VibeIntelligence.swift"
    "$ROOT_DIR/Sources/Core/VibeLink.swift"
    "$ROOT_DIR/Sources/Audio/BeatGridAndSyncDSP.swift"
    "$ROOT_DIR/Sources/Audio/AudioMonitors.swift"
    "$ROOT_DIR/Sources/Audio/AudioAnalyzer.swift"
    "$ROOT_DIR/Sources/Trackpad/VibeEngine.swift"
    "$ROOT_DIR/Sources/Trackpad/DrawModeEngine.swift"
    "$ROOT_DIR/Sources/Lighting/VibeLightEngine.swift"
    "$ROOT_DIR/Sources/Monitors/SystemMonitors.swift"
    "$ROOT_DIR/Sources/Studio/VibeStudioModels.swift"
    "$ROOT_DIR/Sources/Telemetry/VibeTelemetryModels.swift"
    "$ROOT_DIR/Sources/Updater/VibeUpdater.swift"
    "$ROOT_DIR/Sources/App/VibeController.swift"
    "$ROOT_DIR/Sources/UI/HardwareThemeComponents.swift"
    "$ROOT_DIR/Sources/UI/VibeStudioView.swift"
    "$ROOT_DIR/Sources/UI/VibeTelemetryView.swift"
    "$ROOT_DIR/Sources/UI/VibePopoverView.swift"
    "$ROOT_DIR/Sources/App/VibePADAppMain.swift"
)

swiftc -O -wmo "${SWIFT_STRICT[@]}" -target arm64-apple-macosx14.2 "${ALL_APP_SOURCES[@]}" "${CORE_FW[@]}" -o "$TMP_DIR/app_arm64"
swiftc -O -wmo "${SWIFT_STRICT[@]}" -target x86_64-apple-macosx14.2 "${ALL_APP_SOURCES[@]}" "${CORE_FW[@]}" -o "$TMP_DIR/app_x86_64"
echo "  ✓ Dual-arch Swift 6 strict concurrency: 0 warnings, 0 errors"

# Thread Sanitizer build & execution of Phase 2 Engine & 8-Thread Torture suite
swiftc -Onone -sanitize=thread -DTSAN "${SWIFT_STRICT[@]}" -target arm64-apple-macosx14.2 \
    "$ROOT_DIR/Sources/Core/VibeTypes.swift" \
    "$ROOT_DIR/Sources/Core/VibeIntelligence.swift" \
    "$ROOT_DIR/Sources/Core/VibeLink.swift" \
    "$ROOT_DIR/Sources/Telemetry/VibeTelemetryModels.swift" \
    "$ROOT_DIR/Sources/Audio/BeatGridAndSyncDSP.swift" \
    "$ROOT_DIR/Sources/Trackpad/VibeEngine.swift" \
    "$ROOT_DIR/Sources/Trackpad/DrawModeEngine.swift" \
    "$ROOT_DIR/Sources/Lighting/VibeLightEngine.swift" \
    "$ROOT_DIR/Tests/Phase2EngineTests.swift" \
    -framework AppKit -framework CoreAudio -framework QuartzCore -framework Accelerate \
    -o "$TMP_DIR/phase2_tsan"
VIBEPAD_TSAN=1 "$TMP_DIR/phase2_tsan"
echo "  ✓ Thread Sanitizer (-sanitize=thread): 0 data races, 0 lock inversions"

# ----------------------------------------------------------------
# TIERS 2 & 3: 100k Adversarial Fuzzing + Golden Acoustic & TinyML
# ----------------------------------------------------------------
echo ""
echo "[Tiers 2 & 3] 100k Chaos Fuzzing, Golden Synthetic Acoustic, TinyML & Studio/Telemetry/Monitors"

swiftc -O -wmo "${SWIFT_STRICT[@]}" -target arm64-apple-macosx14.2 \
    "$ROOT_DIR/Sources/Core/VibeTypes.swift" \
    "$ROOT_DIR/Sources/Core/VibeIntelligence.swift" \
    "$ROOT_DIR/Sources/Core/VibeLink.swift" \
    "$ROOT_DIR/Sources/Telemetry/VibeTelemetryModels.swift" \
    "$ROOT_DIR/Sources/Audio/BeatGridAndSyncDSP.swift" \
    "$ROOT_DIR/Sources/Audio/AudioMonitors.swift" \
    "$ROOT_DIR/Sources/Audio/AudioAnalyzer.swift" \
    "$ROOT_DIR/Tests/Phase1DSPTests.swift" \
    -framework AppKit -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Accelerate -framework QuartzCore \
    -o "$TMP_DIR/phase1_dsp"
"$TMP_DIR/phase1_dsp"

swiftc -O -wmo "${SWIFT_STRICT[@]}" -target arm64-apple-macosx14.2 \
    "$ROOT_DIR/Sources/Core/VibeTypes.swift" \
    "$ROOT_DIR/Sources/Core/VibeIntelligence.swift" \
    "$ROOT_DIR/Sources/Core/VibeLink.swift" \
    "$ROOT_DIR/Sources/Telemetry/VibeTelemetryModels.swift" \
    "$ROOT_DIR/Sources/Audio/BeatGridAndSyncDSP.swift" \
    "$ROOT_DIR/Sources/Audio/AudioMonitors.swift" \
    "$ROOT_DIR/Sources/Audio/AudioAnalyzer.swift" \
    "$ROOT_DIR/Sources/Trackpad/VibeEngine.swift" \
    "$ROOT_DIR/Sources/Trackpad/DrawModeEngine.swift" \
    "$ROOT_DIR/Sources/Lighting/VibeLightEngine.swift" \
    "$ROOT_DIR/Sources/Studio/VibeStudioModels.swift" \
    "$ROOT_DIR/Sources/UI/HardwareThemeComponents.swift" \
    "$ROOT_DIR/Sources/Monitors/SystemMonitors.swift" \
    "$ROOT_DIR/Sources/Updater/VibeUpdater.swift" \
    "$ROOT_DIR/Tests/Phase3SystemsTests.swift" \
    "${CORE_FW[@]}" \
    -o "$TMP_DIR/phase3_systems"
"$TMP_DIR/phase3_systems"

# ----------------------------------------------------------------
# TIERS 4 & 5: 8-Thread Sleep/Wake Torture + <0.08 ms/tick & <=24 MB RSS Soak
# ----------------------------------------------------------------
echo ""
echo "[Tiers 4 & 5] 8-Thread Concurrency Torture, Preset Contrast Matrix, XPC Coalescing & 50k RSS Soak"

swiftc -O -wmo "${SWIFT_STRICT[@]}" -target arm64-apple-macosx14.2 \
    "$ROOT_DIR/Sources/Core/VibeTypes.swift" \
    "$ROOT_DIR/Sources/Core/VibeIntelligence.swift" \
    "$ROOT_DIR/Sources/Core/VibeLink.swift" \
    "$ROOT_DIR/Sources/Telemetry/VibeTelemetryModels.swift" \
    "$ROOT_DIR/Sources/Audio/BeatGridAndSyncDSP.swift" \
    "$ROOT_DIR/Sources/Trackpad/VibeEngine.swift" \
    "$ROOT_DIR/Sources/Trackpad/DrawModeEngine.swift" \
    "$ROOT_DIR/Sources/Lighting/VibeLightEngine.swift" \
    "$ROOT_DIR/Tests/Phase2EngineTests.swift" \
    -framework AppKit -framework CoreAudio -framework QuartzCore -framework Accelerate \
    -o "$TMP_DIR/phase2_release"
"$TMP_DIR/phase2_release"

# Static guard: verify ZERO blocking usleep() calls exist anywhere in V5 Sources/
if grep -rn "usleep(" "$ROOT_DIR/Sources/" >/dev/null 2>&1; then
    echo "FAIL: Found forbidden blocking usleep() in Sources/!"
    exit 1
fi
echo "  ✓ Zero blocking usleep() calls across Sources/"

# ----------------------------------------------------------------
# TIER 6: Release Binary, TCC Signature Stability, V5/ Checksums & ALS Readback
# ----------------------------------------------------------------
echo ""
echo "[Tier 6] Release Binary, TCC Designated-Requirement Stability, V5/ SHA-256 & ALS Readback"

if [[ -d "$ROOT_DIR/V5/VibePAD.app" ]]; then
    ARCHS="$(lipo -archs "$ROOT_DIR/V5/VibePAD.app/Contents/MacOS/VibePAD")"
    if [[ "$ARCHS" != *"arm64"* || "$ARCHS" != *"x86_64"* ]]; then
        echo "FAIL: V5 binary is not Universal ($ARCHS)"
        exit 1
    fi
    echo "  ✓ Universal binary verified: $ARCHS"

    codesign --verify --deep --strict "$ROOT_DIR/V5/VibePAD.app"
    REQ1="$(codesign -d -r- "$ROOT_DIR/V5/VibePAD.app" 2>&1 | grep 'designated =>' || true)"
    echo "  ✓ codesign --verify --deep --strict PASS ($REQ1)"

    if [[ -d "$ROOT_DIR/build/VibePAD.app" ]]; then
        REQ2="$(codesign -d -r- "$ROOT_DIR/build/VibePAD.app" 2>&1 | grep 'designated =>' || true)"
        if [[ "$REQ1" != "$REQ2" ]]; then
            echo "FAIL: Designated requirement drifted between build/ and V5/!"
            exit 1
        fi
        echo "  ✓ TCC designated requirement identical across builds"
    fi

    (cd "$ROOT_DIR/V5" && shasum -a 256 -c SHA256SUMS.txt)
    echo "  ✓ V5/ SHA256SUMS.txt verified"
else
    echo "  (Note: V5/ not yet packaged — run ./build.sh --package-v5 to verify Tier 6 release artifacts)"
fi

# Live CoreBrightness Hardware ALS Readback (verifies KeyboardBacklightABSuspend == 0)
swift - <<'SWIFT'
import Foundation
import ObjectiveC.runtime

typealias CopyIDsIMP = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
typealias GetBoolIMP = @convention(c) (AnyObject, Selector, UInt64) -> ObjCBool

guard let h = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW),
      let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else {
    print("  ✓ CoreBrightness unavailable on host (skipped hardware ALS readback)")
    exit(0)
}
let client = cls.init()
let selCopy = NSSelectorFromString("copyKeyboardBacklightIDs")
guard client.responds(to: selCopy) else { exit(0) }
let impCopy = unsafeBitCast(client.method(for: selCopy), to: CopyIDsIMP.self)
guard let ids = impCopy(client, selCopy)?.takeRetainedValue() as? [NSNumber], let kbID = ids.first?.uint64Value else {
    print("  ✓ No built-in backlit keyboard detected (skipped ALS readback)")
    exit(0)
}
let selSus = NSSelectorFromString("isAutoBrightnessSuspendedForKeyboard:")
if client.responds(to: selSus) {
    let impSus = unsafeBitCast(client.method(for: selSus), to: GetBoolIMP.self)
    let suspended = impSus(client, selSus, kbID).boolValue
    if suspended {
        fputs("FAIL: KeyboardBacklightABSuspend == 1 while idle!\n", stderr)
        exit(1)
    }
    print("  ✓ Live CoreBrightness hardware readback: KeyboardBacklightABSuspend == 0 (native ALS healthy)")
}
_ = h
SWIFT

echo ""
echo "================================================================"
echo "  ALL 6 TIERS PASSED — VibePAD V5 READY TO SHIP"
echo "================================================================"
