#!/bin/bash
# Builds MenuDots.
#
#   ./build.sh            build build/MenuDots.app for this Mac
#   ./build.sh install    build, install to /Applications and launch
#   ./build.sh release    build a universal app (Apple Silicon + Intel) and zip it
#                         to build/MenuDots.zip
#
# Needs the Xcode Command Line Tools (xcode-select --install); Xcode itself is not needed.
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-build}"
case "$MODE" in
  build | install | release) ;;
  *) echo "Usage: $0 [install | release]" >&2; exit 1 ;;
esac

if ! xcode-select -p >/dev/null 2>&1; then
  echo "The Xcode Command Line Tools are missing. Install them with: xcode-select --install" >&2
  exit 1
fi

APP=build/MenuDots.app
MIN_MACOS=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)
if [[ "$MODE" == release ]]; then ARCHS=(arm64 x86_64); else ARCHS=("$(uname -m)"); fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

# App icon
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
swift Tools/make_icon.swift build/icon-1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Executable: one slice per architecture, merged into a universal binary for a release.
SLICES=()
for arch in "${ARCHS[@]}"; do
  echo "Compiling for ${arch}…"
  swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" \
    Sources/*.swift -o "build/MenuDots-$arch"
  SLICES+=("build/MenuDots-$arch")
done
if (( ${#SLICES[@]} > 1 )); then
  lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/MenuDots"
  rm -f "${SLICES[@]}"
else
  mv "${SLICES[0]}" "$APP/Contents/MacOS/MenuDots"
fi

# Ad-hoc signature. Its requirement is the binary's hash, so every new build needs the
# Accessibility / Screen Recording permissions granted again. (An identifier-only
# requirement does not help: TCC refuses to match it for ad-hoc signed apps.)
codesign --force --sign - "$APP"
echo "Built: $APP"

case "$MODE" in
  install)
    ./install.sh --app "$APP"
    ;;
  release)
    rm -f build/MenuDots.zip
    ditto -c -k --sequesterRsrc --keepParent "$APP" build/MenuDots.zip
    echo "Release archive: build/MenuDots.zip"
    ;;
esac
