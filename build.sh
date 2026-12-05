#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="VibePAD"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
STAGING_DIR="$BUILD_DIR/.staging"
STAGING_APP="$STAGING_DIR/$APP_NAME.app"
CONTENTS_DIR="$STAGING_APP/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MIN_MACOS="14.2"

SOURCES=(
    "$ROOT_DIR/VibeEngine.swift"
    "$ROOT_DIR/VibeLightEngine.swift"
    "$ROOT_DIR/AudioAnalyzer.swift"
    "$ROOT_DIR/VibeUpdater.swift"
    "$ROOT_DIR/VibePADApp.swift"
)

FRAMEWORKS=(
    -framework AppKit
    -framework SwiftUI
    -framework CoreAudio
    -framework AudioToolbox
    -framework AVFoundation
    -framework Accelerate
    -framework Carbon
    -framework ServiceManagement
    -framework IOKit
)

echo "==> Building $APP_NAME (Universal: arm64 + x86_64, macOS $MIN_MACOS+)"
rm -rf "$STAGING_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

# 1. Compile Universal Binary (Apple Silicon + Intel)
ARM_BIN="$STAGING_DIR/${APP_NAME}_arm64"
X86_BIN="$STAGING_DIR/${APP_NAME}_x86_64"

echo "  • Compiling arm64..."
swiftc -O -parse-as-library \
    -target "arm64-apple-macosx${MIN_MACOS}" \
    "${SOURCES[@]}" \
    "${FRAMEWORKS[@]}" \
    -o "$ARM_BIN"

echo "  • Compiling x86_64..."
swiftc -O -parse-as-library \
    -target "x86_64-apple-macosx${MIN_MACOS}" \
    "${SOURCES[@]}" \
    "${FRAMEWORKS[@]}" \
    -o "$X86_BIN"

echo "  • Creating Universal binary..."
lipo -create "$ARM_BIN" "$X86_BIN" -output "$MACOS_DIR/$APP_NAME"
rm -f "$ARM_BIN" "$X86_BIN"
chmod +x "$MACOS_DIR/$APP_NAME"

# 2. Copy Info.plist into staging
cp "$ROOT_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"

# 3. Build crisp AppIcon.icns + Assets.car from image.jpeg inside staging
ICON_SRC="$ROOT_DIR/image.jpeg"
if [[ -f "$ICON_SRC" ]]; then
    echo "  • Generating AppIcon.icns from image.jpeg..."
    ICON_PNG="$STAGING_DIR/icon_1024.png"
    ICONSET_DIR="$STAGING_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"

    # Extract the inner squircle artwork cleanly onto a standard Apple 824x824 macOS icon grid
    # (on a 1024x1024 transparent canvas) with pure black interior and crisp white outline.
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

// 1. Flood-fill from outer corners to find and remove the outer charcoal frame around the white squircle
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

// 2. Measure the bounding box of the non-transparent squircle artwork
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

// 3. Composite onto a standard 1024x1024 macOS icon grid (840x840 centered, aspect-fit)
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

    # Compile Assets.car via actool when Xcode is available so modern macOS IconServices
    # (Finder, Spotlight, Login Items, Privacy & Security) resolves the icon cleanly.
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

    # Write full 10-size AppIcon.icns AFTER actool (actool strips higher sizes from its .icns)
    iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
fi

# 4. Ad-hoc sign inside staging BEFORE moving to final destination (prevents Finder from caching an incomplete icon)
echo "  • Signing bundle (ad-hoc)..."
codesign --force --deep --sign - "$STAGING_APP" >/dev/null 2>&1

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

echo ""
echo "✓ Built successfully: $APP_BUNDLE"
echo "  Run now:   open \"$APP_BUNDLE\""
echo "  Install:   cp -R \"$APP_BUNDLE\" /Applications/"
