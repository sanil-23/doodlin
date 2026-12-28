#!/bin/zsh
# Builds build/Doodlin.app, signed with the "Inputter Signer" certificate if there is one, so the
# Accessibility permission survives rebuilds. Set SIGN_ID to use another; "-" means unsigned.
set -e
cd "${0:A:h}"
APP=build/Doodlin.app
if [[ -z "$SIGN_ID" ]]; then
  security find-certificate -c "Inputter Signer" >/dev/null 2>&1 && SIGN_ID="Inputter Signer" || SIGN_ID=-
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 Sources/*.swift -o "$APP/Contents/MacOS/Doodlin"
cp Info.plist "$APP/Contents/"
cp web/* art/Doodlin.icns art/menubar.svg "$APP/Contents/Resources/"
codesign --force --sign "$SIGN_ID" "$APP"
echo "Built $PWD/$APP (signed with: $SIGN_ID)"
