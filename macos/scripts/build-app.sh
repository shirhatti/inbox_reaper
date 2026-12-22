#!/bin/bash
# Builds "Inbox Reaper.app" and, with --install, copies it to /Applications.
#
# `swift build` can't compile MLX's Metal shaders, so this uses xcodebuild. It
# needs Xcode with the Metal toolchain (xcodebuild -downloadComponent MetalToolchain).
# SIGN_IDENTITY picks the certificate; a stable one lets macOS remember
# "Always Allow" on keychain prompts. "-" signs ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

products=build/dd/Build/Products/Release
app="build/Inbox Reaper.app"
identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"

xcodebuild -quiet -scheme InboxReaper -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/dd -skipMacroValidation \
  CLANG_COVERAGE_MAPPING=NO CLANG_ENABLE_CODE_COVERAGE=NO build

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$products/InboxReaper" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
find "$products" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
swift scripts/icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"

codesign --force --options runtime --sign "${identity:--}" "$app"
codesign --verify --strict "$app"
echo "Built $app (signed: ${identity:-ad hoc})"

if [[ "${1:-}" == "--install" ]]; then
  if pgrep -x InboxReaper >/dev/null; then
    echo "Inbox Reaper is running: quit it, then install again" >&2
    exit 1
  fi
  rm -rf "/Applications/Inbox Reaper.app"
  ditto "$app" "/Applications/Inbox Reaper.app"
  echo "Installed /Applications/Inbox Reaper.app"
fi
