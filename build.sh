#!/bin/zsh
# Builds Redroom.app into ./build.
# Flags:
#   --install            Copy built Redroom.app to ~/Applications and register with Launch Services.
#   --notarize [PROFILE] Sign with $SIGN_IDENTITY (Hardened Runtime), notarize via notarytool,
#                        staple ticket, and write build/Redroom-<version>-macos-arm64.zip.
set -euo pipefail
cd "$(dirname "$0")"

INSTALL=0
NOTARIZE=0
NOTARY_PROFILE="${NOTARY_PROFILE:-nox-notary}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install) INSTALL=1 ;;
    --notarize)
      NOTARIZE=1
      if [[ $# -gt 1 && "${2}" != --* ]]; then
        NOTARY_PROFILE="$2"
        shift
      fi
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

mkdir -p build
rm -rf build/stage build/libredroom.a
mkdir -p build/stage
cp -R src build/stage/src
cat > build/stage/package.blood <<'EOF'
Package {
    name: "redroom"
    entry: "redroom.main"
    toolchain: "0.0.30"
    ffi: Ffi {
        symbols: ["redroom_*"]
    }
}
EOF
(cd build/stage && blood build --release --opt z --lto full --emit staticlib -o ../libredroom.a)
clang -arch arm64 -mmacosx-version-min=15.0 \
  -fobjc-arc -Oz -flto=full -fvisibility=hidden \
  -fno-objc-exceptions -fno-exceptions -fno-asynchronous-unwind-tables -fno-unwind-tables \
  -fmerge-all-constants -DNDEBUG -Wno-deprecated-declarations \
  -Wl,-dead_strip -Wl,-dead_strip_dylibs -Wl,-x -Wl,-S -Wl,-no_exported_symbols -Wl,-no_eh_labels \
  -Wl,-mllvm,-enable-machine-outliner=always -Wl,-mllvm,-machine-outliner-reruns=3 \
  macos/Entry.m build/libredroom.a \
  -framework AppKit -framework Foundation -framework ImageIO -framework CoreGraphics -framework CoreImage \
  -framework CoreServices -framework QuartzCore -framework UniformTypeIdentifiers -framework Vision \
  -framework Photos -framework CoreLocation -framework AVFoundation -framework AVKit -framework CoreMedia \
  -framework VideoToolbox -framework AudioToolbox -framework MediaToolbox -framework MediaPlayer -framework IOKit \
  -framework MediaAccessibility -framework CoreAudio -framework Security -framework Network \
  -o build/Redroom
strip -x build/Redroom
strip build/Redroom
rm -rf build/stage build/libredroom.a
APP=build/Redroom.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/Redroom "$APP/Contents/MacOS/Redroom"
cp Support/Info.plist "$APP/Contents/Info.plist"
# The pinned Blood toolchain emits Mach-O binaries with LC_BUILD_VERSION 15.0.
plutil -replace LSMinimumSystemVersion -string 15.0 "$APP/Contents/Info.plist"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
plutil -convert binary1 "$APP/Contents/Info.plist"

cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  if [[ "$NOTARIZE" -eq 1 ]]; then
    echo "Set SIGN_IDENTITY='Developer ID Application: ...' when using --notarize" >&2
    exit 1
  fi
  codesign --force --sign - "$APP" >/dev/null
else
  codesign --force --deep --options runtime --timestamp \
    --entitlements Support/Redroom.entitlements \
    --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "Built $APP ($VERSION)"

if [[ "$NOTARIZE" -eq 1 ]]; then
  ZIP="build/Redroom-${VERSION}-macos-arm64.zip"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose=4 "$APP"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "Notarized and packaged $ZIP"
  SHA256=$(shasum -a 256 "$ZIP" | awk '{print $1}')
  echo "$SHA256  $ZIP"
  BUILD_NUM=$(plutil -extract CFBundleVersion raw Support/Info.plist)
  MIN_OS=$(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist")
  ZIP_LEN=$(stat -f %z "$ZIP")
  PUB_DATE=$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")
  if [[ -n "${RELEASE_NOTES_FILE:-}" && -f "${RELEASE_NOTES_FILE}" ]]; then
    NOTES=$(cat "$RELEASE_NOTES_FILE")
  else
    NOTES="Redroom ${VERSION} for macOS (Apple Silicon)."
  fi
  APPCAST="build/appcast.xml"
  cat > "$APPCAST" <<APPCAST_EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Redroom</title>
    <link>https://github.com/laurentiusco/redroom</link>
    <description>Most recent updates to Redroom</description>
    <language>en</language>
    <item>
      <title>Version ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD_NUM}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${MIN_OS}</sparkle:minimumSystemVersion>
      <description><![CDATA[${NOTES}]]></description>
      <enclosure url="https://github.com/laurentiusco/redroom/releases/download/v${VERSION}/Redroom-${VERSION}-macos-arm64.zip"
                 length="${ZIP_LEN}"
                 type="application/octet-stream"
                 sparkle:sha256="${SHA256}" />
    </item>
  </channel>
</rss>
APPCAST_EOF
  echo "Generated $APPCAST"
fi

if [[ "$INSTALL" -eq 1 ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Redroom.app
  ditto "$APP" ~/Applications/Redroom.app
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/Redroom.app
  echo "Installed to ~/Applications/Redroom.app"
fi
