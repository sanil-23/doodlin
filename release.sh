#!/bin/zsh
# Builds build/release/Doodlin-<version>.dmg for Apple silicon and Intel. The version comes from Info.plist.
set -e
cd "${0:A:h}"
V=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
OUT=build/release
rm -rf "$OUT"; mkdir -p "$OUT/image"
APP="$OUT/image/Doodlin.app" ARCHS="arm64 x86_64" ./build.sh
codesign --verify --strict "$OUT/image/Doodlin.app"
ln -s /Applications "$OUT/image/Applications"
hdiutil create -quiet -volname Doodlin -srcfolder "$OUT/image" -format UDZO "$OUT/Doodlin-$V.dmg"
rm -rf "$OUT/image"
(cd "$OUT" && shasum -a 256 "Doodlin-$V.dmg" | tee "Doodlin-$V.dmg.sha256")
