#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MachTune"
APP_BUNDLE="$ROOT_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "[1/4] Preparing bundle structure..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR/web"

echo "[2/4] Compiling native arm64 C + Swift binary..."
SMART_OBJ="/tmp/machtune_smart_bridge.o"
clang -O2 -c "$ROOT_DIR/Sources/SmartBridge.c" -o "$SMART_OBJ"
swiftc -swift-version 5 -O \
  -import-objc-header "$ROOT_DIR/Sources/SmartBridge.h" \
  "$SMART_OBJ" \
  "$ROOT_DIR/Sources/Updater.swift" \
  "$ROOT_DIR/Sources/SensorsAndRadio.swift" \
  "$ROOT_DIR/Sources/AudioAndMenuBar.swift" \
  "$ROOT_DIR/Sources/SystemEngine.swift" \
  "$ROOT_DIR/Sources/main.swift" \
  -framework Cocoa \
  -framework WebKit \
  -framework IOKit \
  -framework CoreGraphics \
  -framework CoreAudio \
  -framework CoreWLAN \
  -o "$MACOS_DIR/$APP_NAME"
rm -f "$SMART_OBJ"

echo "[3/4] Copying offline web UI, self-hosted fonts, Phosphor icons, and validated GLSL shader..."
cp -R "$ROOT_DIR/web/" "$RES_DIR/web/"

echo "[4/4] Generating Info.plist and macOS AppIcon.icns..."
cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>ru</string>
  <key>CFBundleExecutable</key>
  <string>MachTune</string>
  <key>CFBundleIdentifier</key>
  <string>com.tsifrokayf.machtune</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MachTune</string>
  <key>CFBundleDisplayName</key>
  <string>MachTune</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>3.1.0</string>
  <key>CFBundleVersion</key>
  <string>310</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
</dict>
</plist>
EOF

# Generate crisp vector-rasterized macOS AppIcon.icns via CoreGraphics in Swift
ICONSET="/tmp/MachTune.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
python3 - << 'PY'
import subprocess, tempfile, os

swift_icon = r'''
import AppKit
let sizes = [16, 32, 64, 128, 256, 512, 1024]
let outDir = "/tmp/MachTune.iconset"
for s in sizes {
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let pad = CGFloat(s) * 0.08
    let card = rect.insetBy(dx: pad, dy: pad)
    let r = card.width * 0.22
    let path = NSBezierPath(roundedRect: card, xRadius: r, yRadius: r)
    NSColor(calibratedRed: 0.086, green: 0.098, blue: 0.118, alpha: 1.0).setFill()
    path.fill()
    NSColor(calibratedWhite: 1.0, alpha: 0.14).setStroke()
    path.lineWidth = max(1.0, CGFloat(s) * 0.015)
    path.stroke()

    // Precision harmonic signal wave in Signal Vermilion
    let wave = NSBezierPath()
    let steps = 48
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps)
        let x = card.minX + card.width * (0.16 + t * 0.68)
        let env = sin(t * .pi)
        let y = card.midY + sin(t * .pi * 3.0) * env * card.height * 0.26
        if i == 0 { wave.move(to: NSPoint(x: x, y: y)) }
        else { wave.line(to: NSPoint(x: x, y: y)) }
    }
    NSColor(calibratedRed: 0.941, green: 0.384, blue: 0.220, alpha: 1.0).setStroke()
    wave.lineWidth = max(1.5, CGFloat(s) * 0.07)
    wave.lineCapStyle = .round
    wave.lineJoinStyle = .round
    wave.stroke()
    img.unlockFocus()

    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        let map: [(Int, String)] = [
            (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"), (32, "icon_32x32.png"),
            (64, "icon_32x32@2x.png"), (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
            (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"), (512, "icon_512x512.png"),
            (1024, "icon_512x512@2x.png")
        ]
        for (sz, name) in map where sz == s {
            try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
        }
    }
}
'''
with tempfile.NamedTemporaryFile("w", suffix=".swift", delete=False) as f:
    f.write(swift_icon)
    path = f.name
subprocess.run(["swift", path], check=True)
os.unlink(path)
PY

iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns"
rm -rf "$ICONSET"

codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Built successfully: $APP_BUNDLE"
du -sh "$APP_BUNDLE"
