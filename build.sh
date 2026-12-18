#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="VibePAD"
VERSION="5.0.0"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
STAGING_DIR="$BUILD_DIR/.staging"
STAGING_APP="$STAGING_DIR/$APP_NAME.app"
CONTENTS_DIR="$STAGING_APP/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MIN_MACOS="14.2"

PACKAGE_V5=0
for arg in "$@"; do
    case "$arg" in
        --package-v5) PACKAGE_V5=1 ;;
    esac
done

SOURCES=(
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

FRAMEWORKS=(
    -framework AppKit
    -framework SwiftUI
    -framework CoreAudio
    -framework CoreGraphics
    -framework CoreText
    -framework AudioToolbox
    -framework AVFoundation
    -framework Accelerate
    -framework Carbon
    -framework QuartzCore
    -framework ServiceManagement
    -framework IOKit
    -framework UniformTypeIdentifiers
)

SWIFT_FLAGS=(
    -O
    -wmo
    -parse-as-library
    -swift-version 6
    -strict-concurrency=complete
    -warnings-as-errors
)

echo "==> Building $APP_NAME v$VERSION (Universal: arm64 + x86_64, Swift 6 strict concurrency, macOS $MIN_MACOS+)"
rm -rf "$STAGING_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

# 1. Compile Universal Binary (Apple Silicon + Intel)
ARM_BIN="$STAGING_DIR/${APP_NAME}_arm64"
X86_BIN="$STAGING_DIR/${APP_NAME}_x86_64"

echo "  • Compiling arm64..."
swiftc "${SWIFT_FLAGS[@]}" \
    -target "arm64-apple-macosx${MIN_MACOS}" \
    "${SOURCES[@]}" \
    "${FRAMEWORKS[@]}" \
    -o "$ARM_BIN"

echo "  • Compiling x86_64..."
swiftc "${SWIFT_FLAGS[@]}" \
    -target "x86_64-apple-macosx${MIN_MACOS}" \
    "${SOURCES[@]}" \
    "${FRAMEWORKS[@]}" \
    -o "$X86_BIN"

echo "  • Creating Universal binary..."
lipo -create "$ARM_BIN" "$X86_BIN" -output "$MACOS_DIR/$APP_NAME"
rm -f "$ARM_BIN" "$X86_BIN"
chmod +x "$MACOS_DIR/$APP_NAME"

# 2. Copy Info.plist and bundled A25X Fonts (SIL OFL Exo 2 & Saira Condensed) into staging
cp "$ROOT_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"
if [[ -d "$ROOT_DIR/Resources/Fonts" ]]; then
    echo "  • Bundling A25X hardware fonts (Exo 2 + Saira Condensed)..."
    mkdir -p "$RESOURCES_DIR/Fonts"
    cp "$ROOT_DIR/Resources/Fonts/"*.ttf "$RESOURCES_DIR/Fonts/"
fi

# 3. Build crisp AppIcon.icns + Assets.car from image.jpeg inside staging
ICON_SRC="$ROOT_DIR/image.jpeg"
if [[ -f "$ICON_SRC" ]]; then
    echo "  • Generating AppIcon.icns from image.jpeg..."
    ICON_PNG="$STAGING_DIR/icon_1024.png"
    ICONSET_DIR="$STAGING_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"

    swift - "$ICON_SRC" "$ICON_PNG" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

let srcPath = CommandLine.arguments[1]
let dstPath = CommandLine.arguments[2]

guard let nsImg = NSImage(contentsOfFile: srcPath),
      let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load icon image\n", stderr)
    exit(1)
}

let srcW = cgImg.width
let srcH = cgImg.height
let srcBytesPerRow = srcW * 4
var srcPixels = [UInt8](repeating: 0, count: srcH * srcBytesPerRow)

guard let srcCtx = CGContext(
    data: &srcPixels,
    width: srcW,
    height: srcH,
    bitsPerComponent: 8,
    bytesPerRow: srcBytesPerRow,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }

srcCtx.interpolationQuality = .high
srcCtx.draw(cgImg, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))

var visited = [Bool](repeating: false, count: srcW * srcH)
var queue = [Int]()
queue.reserveCapacity(srcW * srcH / 2)

func enqueue(_ x: Int, _ y: Int) {
    let idx = y * srcW + x
    if !visited[idx] {
        visited[idx] = true
        queue.append(idx)
    }
}

enqueue(0, 0)
enqueue(srcW - 1, 0)
enqueue(0, srcH - 1)
enqueue(srcW - 1, srcH - 1)

var head = 0
while head < queue.count {
    let idx = queue[head]
    head += 1
    let p = idx * 4
    let r = Int(srcPixels[p])
    let g = Int(srcPixels[p + 1])
    let b = Int(srcPixels[p + 2])
    let lum = (r + g + b) / 3

    if lum >= 110 { continue }

    if lum >= 55 {
        let alpha = Float(lum - 55) / 55.0
        srcPixels[p + 0] = UInt8(min(255, Float(r) * alpha))
        srcPixels[p + 1] = UInt8(min(255, Float(g) * alpha))
        srcPixels[p + 2] = UInt8(min(255, Float(b) * alpha))
        srcPixels[p + 3] = UInt8(min(255, 255.0 * alpha))
        continue
    }

    srcPixels[p + 0] = 0
    srcPixels[p + 1] = 0
    srcPixels[p + 2] = 0
    srcPixels[p + 3] = 0

    let x = idx % srcW
    let y = idx / srcW
    if x > 0        { enqueue(x - 1, y) }
    if x < srcW - 1 { enqueue(x + 1, y) }
    if y > 0        { enqueue(x, y - 1) }
    if y < srcH - 1 { enqueue(x, y + 1) }
}

var minX = srcW, maxX = 0, minY = srcH, maxY = 0
for y in 0..<srcH {
    for x in 0..<srcW {
        let a = srcPixels[(y * srcW + x) * 4 + 3]
        if a > 20 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
}

guard let cleanCG = srcCtx.makeImage() else { exit(1) }
let cropRect = CGRect(
    x: minX,
    y: minY,
    width: max(1, maxX - minX + 1),
    height: max(1, maxY - minY + 1)
)
guard let croppedCG = cleanCG.cropping(to: cropRect) else { exit(1) }

let outSize = 1024
let outBytesPerRow = outSize * 4
var outPixels = [UInt8](repeating: 0, count: outSize * outBytesPerRow)
guard let outCtx = CGContext(
    data: &outPixels,
    width: outSize,
    height: outSize,
    bitsPerComponent: 8,
    bytesPerRow: outBytesPerRow,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }

outCtx.interpolationQuality = .high
outCtx.clear(CGRect(x: 0, y: 0, width: outSize, height: outSize))

let targetBox: CGFloat = 840.0
let scale = min(targetBox / CGFloat(cropRect.width), targetBox / CGFloat(cropRect.height))
let drawW = CGFloat(cropRect.width) * scale
let drawH = CGFloat(cropRect.height) * scale
let drawRect = CGRect(
    x: (CGFloat(outSize) - drawW) * 0.5,
    y: (CGFloat(outSize) - drawH) * 0.5,
    width: drawW,
    height: drawH
)
outCtx.draw(croppedCG, in: drawRect)

guard let finalCG = outCtx.makeImage() else { exit(1) }
let rep = NSBitmapImageRep(cgImage: finalCG)
guard let pngData = rep.representation(using: .png, properties: [:]) else { exit(1) }
try pngData.write(to: URL(fileURLWithPath: dstPath))
SWIFT

    sips -z 16 16     "$ICON_PNG" --out "$ICONSET_DIR/icon_16x16.png"      >/dev/null
    sips -z 32 32     "$ICON_PNG" --out "$ICONSET_DIR/icon_16x16@2x.png"   >/dev/null
    sips -z 32 32     "$ICON_PNG" --out "$ICONSET_DIR/icon_32x32.png"      >/dev/null
    sips -z 64 64     "$ICON_PNG" --out "$ICONSET_DIR/icon_32x32@2x.png"   >/dev/null
    sips -z 128 128   "$ICON_PNG" --out "$ICONSET_DIR/icon_128x128.png"    >/dev/null
    sips -z 256 256   "$ICON_PNG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   "$ICON_PNG" --out "$ICONSET_DIR/icon_256x256.png"    >/dev/null
    sips -z 512 512   "$ICON_PNG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   "$ICON_PNG" --out "$ICONSET_DIR/icon_512x512.png"    >/dev/null
    cp "$ICON_PNG"                      "$ICONSET_DIR/icon_512x512@2x.png"

    if xcrun --find actool >/dev/null 2>&1; then
        echo "  • Compiling Assets.car..."
        XCASSETS_DIR="$STAGING_DIR/Assets.xcassets"
        APPICONSET_DIR="$XCASSETS_DIR/AppIcon.appiconset"
        mkdir -p "$APPICONSET_DIR"

        cp "$ICONSET_DIR/icon_16x16.png"      "$APPICONSET_DIR/icon_16.png"
        cp "$ICONSET_DIR/icon_16x16@2x.png"   "$APPICONSET_DIR/icon_32.png"
        cp "$ICONSET_DIR/icon_32x32.png"      "$APPICONSET_DIR/icon_32_1x.png"
        cp "$ICONSET_DIR/icon_32x32@2x.png"   "$APPICONSET_DIR/icon_64.png"
        cp "$ICONSET_DIR/icon_128x128.png"    "$APPICONSET_DIR/icon_128.png"
        cp "$ICONSET_DIR/icon_128x128@2x.png" "$APPICONSET_DIR/icon_256.png"
        cp "$ICONSET_DIR/icon_256x256.png"    "$APPICONSET_DIR/icon_256_1x.png"
        cp "$ICONSET_DIR/icon_256x256@2x.png" "$APPICONSET_DIR/icon_512.png"
        cp "$ICONSET_DIR/icon_512x512.png"    "$APPICONSET_DIR/icon_512_1x.png"
        cp "$ICONSET_DIR/icon_512x512@2x.png" "$APPICONSET_DIR/icon_1024.png"

        cat > "$XCASSETS_DIR/Contents.json" <<'JSON'
{ "info" : { "author" : "xcode", "version" : 1 } }
JSON
        cat > "$APPICONSET_DIR/Contents.json" <<'JSON'
{
  "images" : [
    { "filename" : "icon_16.png",     "idiom" : "mac", "scale" : "1x", "size" : "16x16" },
    { "filename" : "icon_32.png",     "idiom" : "mac", "scale" : "2x", "size" : "16x16" },
    { "filename" : "icon_32_1x.png",  "idiom" : "mac", "scale" : "1x", "size" : "32x32" },
    { "filename" : "icon_64.png",     "idiom" : "mac", "scale" : "2x", "size" : "32x32" },
    { "filename" : "icon_128.png",    "idiom" : "mac", "scale" : "1x", "size" : "128x128" },
    { "filename" : "icon_256.png",    "idiom" : "mac", "scale" : "2x", "size" : "128x128" },
    { "filename" : "icon_256_1x.png", "idiom" : "mac", "scale" : "1x", "size" : "256x256" },
    { "filename" : "icon_512.png",    "idiom" : "mac", "scale" : "2x", "size" : "256x256" },
    { "filename" : "icon_512_1x.png", "idiom" : "mac", "scale" : "1x", "size" : "512x512" },
    { "filename" : "icon_1024.png",   "idiom" : "mac", "scale" : "2x", "size" : "512x512" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON

        xcrun actool "$XCASSETS_DIR" \
            --compile "$RESOURCES_DIR" \
            --platform macosx \
            --minimum-deployment-target "$MIN_MACOS" \
            --app-icon AppIcon \
            --output-partial-info-plist "$STAGING_DIR/asset_info.plist" >/dev/null
    fi

    iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
fi

# 4. VP-4 Persistent Code Signing (Preserves macOS TCC System Audio & Mic permissions across rebuilds)
SIGN_IDENTITY=""
if [[ -x "$ROOT_DIR/scripts/ensure_local_signer.sh" ]]; then
    "$ROOT_DIR/scripts/ensure_local_signer.sh" --ensure >/dev/null 2>&1 || true
    ID_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep -E 'Developer ID Application|Apple Development|VibePAD Local Signer' | head -n 1 || true)"
    if [[ -n "$ID_LINE" ]]; then
        SIGN_IDENTITY="$(printf '%s\n' "$ID_LINE" | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-F]+)[[:space:]]+".*".*$/\1/')"
    fi
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "  • Signing bundle with persistent identity ($SIGN_IDENTITY)..."
    if ! codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "com.vibepad.app" "$STAGING_APP" >/dev/null 2>&1; then
        echo "  • Falling back to stable-requirement ad-hoc signing..."
        codesign --force --deep --sign - --identifier "com.vibepad.app" -r='designated => identifier "com.vibepad.app"' "$STAGING_APP" >/dev/null 2>&1
    fi
else
    echo "  • Signing bundle (stable-requirement ad-hoc)..."
    codesign --force --deep --sign - --identifier "com.vibepad.app" -r='designated => identifier "com.vibepad.app"' "$STAGING_APP" >/dev/null 2>&1
fi

# 5. Atomic swap into build/VibePAD.app and refresh LaunchServices & Finder icon cache
rm -rf "$APP_BUNDLE"
mv "$STAGING_APP" "$APP_BUNDLE"
rm -rf "$STAGING_DIR"
touch "$APP_BUNDLE"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$APP_BUNDLE" >/dev/null 2>&1 || true
fi
osascript -e "tell application \"Finder\" to update POSIX file \"$APP_BUNDLE\"" >/dev/null 2>&1 || true

# 6. Optional V5/ Release Packaging (.app, .zip, .dmg, SHA256SUMS.txt)
if [[ "$PACKAGE_V5" -eq 1 ]]; then
    V5_DIR="$ROOT_DIR/V5"
    ZIP_NAME="VibePAD-v${VERSION}.zip"
    DMG_NAME="VibePAD-v${VERSION}.dmg"
    echo "  • Packaging V5/ release artifacts..."
    rm -rf "$V5_DIR"
    mkdir -p "$V5_DIR"
    cp -R "$APP_BUNDLE" "$V5_DIR/VibePAD.app"

    ditto -c -k --sequesterRsrc --keepParent "$V5_DIR/VibePAD.app" "$V5_DIR/$ZIP_NAME"

    DMG_STAGE="$BUILD_DIR/.dmg_stage"
    rm -rf "$DMG_STAGE"
    mkdir -p "$DMG_STAGE"
    cp -R "$V5_DIR/VibePAD.app" "$DMG_STAGE/VibePAD.app"
    ln -s /Applications "$DMG_STAGE/Applications"
    hdiutil create -volname "VibePAD V5" -srcfolder "$DMG_STAGE" -ov -format UDZO "$V5_DIR/$DMG_NAME" >/dev/null
    rm -rf "$DMG_STAGE"

    (cd "$V5_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt)
    echo "  ✓ Packaged $V5_DIR ($ZIP_NAME, $DMG_NAME, SHA256SUMS.txt)"
fi

echo ""
echo "✓ Built successfully: $APP_BUNDLE"
echo "  Run now:   open \"$APP_BUNDLE\""
echo "  Install:   cp -R \"$APP_BUNDLE\" /Applications/"
