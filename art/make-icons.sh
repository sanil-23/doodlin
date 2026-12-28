#!/bin/zsh
# Turns the SVGs in this folder into Doodlin.icns (Mac app) and web/icon.png (tablet).
set -e
cd "${0:A:h}"
T=$(mktemp -d); mkdir "$T/Doodlin.iconset"
cat > "$T/r.swift" <<'S'
import AppKit
let a = CommandLine.arguments, n = Int(a[3])!, svg = NSImage(contentsOfFile: a[1])!
let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
svg.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
S
swiftc "$T/r.swift" -o "$T/r"
for s in 16 32 128 256 512; do
  "$T/r" logo.svg "$T/Doodlin.iconset/icon_${s}x$s.png" $s
  "$T/r" logo.svg "$T/Doodlin.iconset/icon_${s}x$s@2x.png" $((s * 2))
done
iconutil -c icns "$T/Doodlin.iconset" -o Doodlin.icns
"$T/r" logo-square.svg ../web/icon.png 512
rm -rf "$T"
