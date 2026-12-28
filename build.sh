#!/bin/zsh
# Builds build/Doodlin.app, signed with the "Inputter Signer" certificate if there is one, so the
# Accessibility permission survives rebuilds. Set SIGN_ID to use another; "-" means unsigned.
set -e
cd "${0:A:h}"
APP=${APP:-build/Doodlin.app}
ARCHS=(${=ARCHS:-arm64})   # release.sh builds "arm64 x86_64"
if [[ -z "$SIGN_ID" ]]; then
  security find-certificate -c "Inputter Signer" >/dev/null 2>&1 && SIGN_ID="Inputter Signer" || SIGN_ID=-
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for a in $ARCHS; do
  swiftc -O -swift-version 5 -target $a-apple-macosx14.0 Sources/*.swift -o "$APP/Contents/MacOS/Doodlin-$a"
done
lipo -create "$APP"/Contents/MacOS/Doodlin-* -output "$APP/Contents/MacOS/Doodlin"
rm "$APP"/Contents/MacOS/Doodlin-*
cp Info.plist "$APP/Contents/"
cp web/* art/Doodlin.icns art/menubar.svg "$APP/Contents/Resources/"
codesign --force --sign "$SIGN_ID" "$APP"
echo "Built $APP (signed with: $SIGN_ID)"
