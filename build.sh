#!/bin/zsh
# Builds Loupe.app into ./build. Pass --install to copy it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build
blood build --release --opt z --lto full -o build/Loupe
strip build/Loupe
APP=build/Loupe.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/Loupe "$APP/Contents/MacOS/Loupe"
cp Support/Info.plist "$APP/Contents/Info.plist"
# The pinned Blood toolchain emits Mach-O binaries with LC_BUILD_VERSION 15.0.
plutil -replace LSMinimumSystemVersion -string 15.0 "$APP/Contents/Info.plist"
plutil -convert binary1 "$APP/Contents/Info.plist"

cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Loupe.app
  ditto "$APP" ~/Applications/Loupe.app
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/Loupe.app
  echo "Installed to ~/Applications/Loupe.app"
fi
