#!/bin/zsh
# Builds the downloadable Mac app: dist/Mac Remote.app and dist/Mac-Remote.dmg (Apple silicon and Intel).
#
#   ./build-app.sh                       works without any certificate (signed ad hoc, for your own Mac)
#   ./build-app.sh --notarize <profile>  for a public release; <profile> is a `notarytool store-credentials` name
#
# To hand it to other people, sign it with a Developer ID certificate and notarize it. They need no
# certificate or developer account. Settings, from the environment or local.env:
#   APP_ID=com.you.macremote.mac    bundle id (keep it the same across releases: permissions are tied to it)
#   APP_VERSION=1.0
#   APP_SIGN_ID="Developer ID Application: …"   default: the first Developer ID found, else ad hoc
set -euo pipefail
HERE=${0:A:h}
[[ -f "$HERE/local.env" ]] && source "$HERE/local.env"
APP_ID=${APP_ID:-com.example.macremote.mac}
APP_VERSION=${APP_VERSION:-1.0}
NOTARIZE=""
if [[ "${1:-}" == "--notarize" ]]; then NOTARIZE=${2:?Give the notarytool keychain profile name}; fi
if [[ -z "${APP_SIGN_ID:-}" ]]; then
  APP_SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ {print $2; exit}')
  APP_SIGN_ID=${APP_SIGN_ID:--}
fi
[[ -n "$NOTARIZE" && "$APP_SIGN_ID" == "-" ]] && { echo "Notarizing needs a Developer ID certificate."; exit 1; }

DIST="$HERE/dist"
WORK=$(mktemp -d)
APP="$WORK/dmg/Mac Remote.app"
mkdir -p "$DIST" "$WORK/src" "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$HERE/macremoted.swift" "$WORK/src/main.swift"  # top-level code has to live in main.swift
for arch in arm64 x86_64; do
  echo "Building for $arch…"
  swiftc -O -D STANDALONE -target $arch-apple-macos14.0 -o "$WORK/app-$arch" "$WORK/src/main.swift" "$HERE/MacApp.swift"
done
lipo -create "$WORK/app-arm64" "$WORK/app-x86_64" -output "$APP/Contents/MacOS/Mac Remote"
clang -O2 -dynamiclib -fobjc-arc -arch arm64 -arch arm64e -arch x86_64 -mmacosx-version-min=14.0 -framework AppKit \
  -o "$APP/Contents/Resources/libnowplaying.dylib" "$HERE/nowplaying.m"

cp "$HERE/MacApp-Info.plist" "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string "$APP_ID" "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$APP_VERSION" "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$APP_VERSION" "$APP/Contents/Info.plist"
ICONS="$WORK/AppIcon.iconset"
mkdir "$ICONS"
for size in 16 32 128 256 512; do
  sips -z $size $size "$HERE/../ios/App/Assets.xcassets/AppIcon.appiconset/icon.png" --out "$ICONS/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$HERE/../ios/App/Assets.xcassets/AppIcon.appiconset/icon.png" --out "$ICONS/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONS" -o "$APP/Contents/Resources/AppIcon.icns"

SIGN=(codesign -f -s "$APP_SIGN_ID")
[[ "$APP_SIGN_ID" != "-" ]] && SIGN+=(--timestamp --options runtime)
$SIGN "$APP/Contents/Resources/libnowplaying.dylib"
$SIGN --entitlements "$HERE/MacApp.entitlements" "$APP"
codesign --verify --strict --deep "$APP"

DMG="$DIST/Mac-Remote.dmg"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -ov -volname "Mac Remote" -srcfolder "$WORK/dmg" -format UDZO "$DMG"
[[ "$APP_SIGN_ID" != "-" ]] && codesign -f -s "$APP_SIGN_ID" --timestamp "$DMG"
if [[ -n "$NOTARIZE" ]]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARIZE" --wait
  xcrun stapler staple "$DMG"
fi
ditto "$APP" "$DIST/Mac Remote.app"
echo "Built $DMG"
[[ "$APP_SIGN_ID" == "-" ]] && echo "Signed ad hoc: fine on this Mac, but other Macs will refuse to open it."
[[ -z "$NOTARIZE" ]] && echo "Not notarized: Macs that download it will block it. See the top of this script."
exit 0
