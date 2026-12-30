#!/bin/zsh
# Compile an isolated app with a private window test. No test hooks in Loupe.app.
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d "${TMPDIR:-/tmp}/LoupeSmoke.XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
cp -R macos src "$temp/"
cp Tests/Smoke.m "$temp/macos/"
sed -i '' 's/"loupe_run"/"loupe_smoke"/; s/"loupe_trash"/"loupe_test_trash"/' "$temp/src/platform.blood"
sed 's/"macos\/App.m"/"macos\/Smoke.m", "macos\/App.m"/' package.blood > "$temp/package.blood"
mkdir -p "$temp/photos/Trip" "$temp/photos/.hidden" "$temp/photos/Test.app/Contents"
sips -s format png Support/AppIcon.icns --out "$temp/photos/photo10.png" >/dev/null
cd "$temp"
sips -s format jpeg -z 480 800 photos/photo10.png --out photos/photo2.jpg >/dev/null
cp photos/photo10.png photos/Trip/nested.png
cp photos/photo10.png photos/.hidden/hidden.png
cp photos/photo10.png photos/Test.app/Contents/icon.png
blood build --release -o LoupeSmoke
./LoupeSmoke "$temp/photos"
