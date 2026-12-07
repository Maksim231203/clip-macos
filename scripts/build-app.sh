#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${1:-release}"
swift build -c "$configuration"
binary="$(swift build -c "$configuration" --show-bin-path)/Clip"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Clip.app"
app="$PWD/dist/Clip.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$PWD/dist"
install -m 755 "$binary" "$bundle/Contents/MacOS/Clip"
install -m 644 Resources/Info.plist "$bundle/Contents/Info.plist"
install -m 644 Resources/AppIcon.icns Resources/MenuIcon*.png "$bundle/Contents/Resources/"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [ -e "$app" ]; then
    mv "$app" "$stage/previous.app"
fi
if ! mv "$bundle" "$app"; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
echo "$app"
