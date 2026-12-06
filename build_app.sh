#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Pulse"
DEFAULT_VERSION="$(git -C "${ROOT_DIR}" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
APP_VERSION="${APP_VERSION:-${DEFAULT_VERSION:-1.0.0}}"
APP_BUILD="${APP_BUILD:-1}"
BUILD_UNIVERSAL="${BUILD_UNIVERSAL:-0}"
APP_BUNDLE="${ROOT_DIR}/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RESOURCES_DIR="${CONTENTS}/Resources"

cd "${ROOT_DIR}"
if [ "${BUILD_UNIVERSAL}" = "1" ]; then
    echo "Building ${APP_NAME} v${APP_VERSION} (universal: arm64 + x86_64)..."
    swift build -c release --arch arm64 -Xswiftc -Osize
    swift build -c release --arch x86_64 -Xswiftc -Osize
    ARM_BIN="$(swift build -c release --arch arm64 --show-bin-path)/${APP_NAME}"
    X64_BIN="$(swift build -c release --arch x86_64 --show-bin-path)/${APP_NAME}"
    BIN_PATH="${ROOT_DIR}/.build/${APP_NAME}-universal"
    lipo -create "${ARM_BIN}" "${X64_BIN}" -output "${BIN_PATH}"
else
    echo "Building ${APP_NAME} v${APP_VERSION} (release)..."
    swift build -c release -Xswiftc -Osize
    BIN_PATH="$(swift build -c release -Xswiftc -Osize --show-bin-path)/${APP_NAME}"
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
strip -x "${MACOS_DIR}/${APP_NAME}" 2>/dev/null || true
chmod +x "${MACOS_DIR}/${APP_NAME}"

# Generate studio-crafted macOS Sequoia squircle AppIcon.icns from assets/icon_master.jpg
ICONSET_DIR="${ROOT_DIR}/.build/AppIcon.iconset"
MASTER_IMG="${ROOT_DIR}/assets/icon_master.jpg"
rm -rf "${ICONSET_DIR}"
mkdir -p "${ICONSET_DIR}"
swift - "${ICONSET_DIR}" "${MASTER_IMG}" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

let outDir = CommandLine.arguments[1]
let masterPath = CommandLine.arguments[2]
guard let masterNSImage = NSImage(contentsOfFile: masterPath),
      let masterCG = masterNSImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Missing master icon at \(masterPath)\n", stderr)
    exit(1)
}

let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

let cs = CGColorSpaceCreateDeviceRGB()

for (px, name) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    cg.setShouldAntialias(true)
    cg.interpolationQuality = .high

    let inset = s * 0.096
    let card = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerR = card.width * 0.225
    let cardPath = CGPath(roundedRect: card, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

    // 1. Soft macOS Sequoia ambient drop shadow
    if px >= 32 {
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -s * 0.018),
            blur: s * 0.036,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36)
        )
        cg.setFillColor(CGColor(red: 0.03, green: 0.06, blue: 0.13, alpha: 1.0))
        cg.addPath(cardPath)
        cg.fillPath()
        cg.restoreGState()
    }

    // 2. Clip to squircle and draw high-res 3D studio master artwork with balanced breathing margin
    cg.saveGState()
    cg.addPath(cardPath)
    cg.clip()

    cg.setFillColor(CGColor(red: 0.024, green: 0.051, blue: 0.110, alpha: 1.0))
    cg.fill(card)

    let artInset = s * 0.042
    let artRect = CGRect(x: artInset, y: artInset, width: s - artInset * 2, height: s - artInset * 2)
    cg.draw(masterCG, in: artRect)
    cg.restoreGState()

    // 3. Subtle top-lit specular squircle glass rim
    cg.saveGState()
    let rimInset = max(0.5, s * 0.006)
    let rimRect = card.insetBy(dx: rimInset, dy: rimInset)
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: cornerR - rimInset, cornerHeight: cornerR - rimInset, transform: nil)
    let strokedRim = rimPath.copy(
        strokingWithWidth: max(0.8, s * 0.011),
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    cg.addPath(strokedRim)
    cg.clip()
    let rimGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.28),
            CGColor(red: 0.38, green: 0.82, blue: 0.98, alpha: 0.12),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.04)
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    cg.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: card.minX, y: card.maxY),
        end: CGPoint(x: card.maxX, y: card.minY),
        options: []
    )
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: (outDir as NSString).appendingPathComponent(name)))
    }
}
SWIFT

iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "${ICONSET_DIR}"

cat > "${CONTENTS}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>Pulse</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>app.pulse.Pulse</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Pulse</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Pulse 用于读取已连接蓝牙外设的电池电量。</string>
</dict>
</plist>
EOF

SIGN_IDENTITY="${PULSE_CODESIGN_IDENTITY:-}"
if [ -z "${SIGN_IDENTITY}" ] && security find-identity -p codesigning 2>/dev/null | grep -q '"Pulse Dev"'; then
    SIGN_IDENTITY="Pulse Dev"
fi
if [ -n "${SIGN_IDENTITY}" ]; then
    codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
else
    codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi

echo "Built: ${APP_BUNDLE}"
