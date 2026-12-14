#!/bin/bash
# Build a local app bundle without looking up a signing identity.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product EarTune
bin="$(swift build -c release --show-bin-path)/EarTune"

app="build/EarTune.app"
if [[ -L build || -L "$app" || -e "$app" ]]; then
    echo "Choose a clean build directory. Move any existing $app aside first." >&2
    exit 1
fi
mkdir -p build
work=$(mktemp -d build/.eartune.XXXXXXXX)
trap 'if [[ -d "$work" ]]; then /usr/bin/find "$work" -depth -delete; fi' EXIT
bundle="$work/EarTune.app"
mkdir -p "$bundle/Contents/MacOS"
cp "$bin" "$bundle/Contents/MacOS/EarTune"
cp Resources/Info.plist "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --timestamp=none --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
mv "$bundle" "$app"
echo "Built $app"
