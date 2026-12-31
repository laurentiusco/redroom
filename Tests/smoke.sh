#!/bin/zsh
# Compile an isolated app with a private window test. No test hooks in Redroom.app.
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d "${TMPDIR:-/tmp}/RedroomSmoke.XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
cp -R macos src "$temp/"
cp Tests/Smoke.m "$temp/macos/"
sed -i '' 's/"redroom_run"/"redroom_smoke"/; s/"redroom_trash"/"redroom_test_trash"/' "$temp/src/platform.blood"
sed 's/"macos\/Unity.m"/"macos\/Smoke.m", "macos\/Unity.m"/' package.blood > "$temp/package.blood"
mkdir -p "$temp/photos/Trip" "$temp/photos/.hidden" "$temp/photos/Test.app/Contents"
sips -s format png Support/AppIcon.icns --out "$temp/photos/photo10.png" >/dev/null
cd "$temp"
sips -s format jpeg -z 480 800 photos/photo10.png --out photos/photo2.jpg >/dev/null
cp photos/photo10.png photos/Trip/nested.png
cp photos/photo10.png photos/.hidden/hidden.png
cp photos/photo10.png photos/Test.app/Contents/icon.png
if command -v ffmpeg >/dev/null 2>&1; then
  mkdir -p "$temp/media"
  ffmpeg -v error -y -f lavfi -i testsrc=duration=1.2:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=1.2 \
    -c:v libx264 -pix_fmt yuv420p -c:a aac "$temp/media/clip.mkv"
  ffmpeg -v error -y -f lavfi -i testsrc=duration=1.2:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=1.2 \
    -c:v libvpx-vp9 -pix_fmt yuv420p -b:v 200k -c:a libopus "$temp/media/clip.webm"
  ffmpeg -v error -y -f lavfi -i testsrc=duration=1.0:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=1.0 \
    -c:v hevc_videotoolbox -pix_fmt yuv420p -c:a flac "$temp/media/hevc.mkv" 2>/dev/null || true
  ffmpeg -v error -y -f lavfi -i testsrc=duration=1.0:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=1.0 \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -f mpegts "$temp/media/clip.ts"
  ffmpeg -v error -y -f lavfi -i testsrc=duration=1.0:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=1.0 \
    -c:v mjpeg -pix_fmt yuvj420p -q:v 5 -c:a pcm_s16le "$temp/media/clip.avi"
  ffmpeg -v error -y -f lavfi -i testsrc=duration=1.0:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=1.0 \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -f flv "$temp/media/clip.flv"
  ffmpeg -v error -y -f lavfi -i sine=frequency=440:duration=1.0 -c:a libopus "$temp/media/tone.opus"
  ffmpeg -v error -y -f lavfi -i sine=frequency=440:duration=1.0 -c:a libmp3lame "$temp/media/tone.mp3"
fi
blood build --release -o RedroomSmoke
./RedroomSmoke "$temp/photos"
