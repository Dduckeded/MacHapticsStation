#!/bin/zsh
# Build Mac Haptics Station into /Applications (same pattern as
# FlydigiLoopback/MacSpaceStation/build.sh — plain swiftc, no Xcode project).
set -eu
cd "${0:A:h}"

destination="${MAC_HAPTICS_APP_PATH:-/Applications/Mac Haptics Station.app}"
[[ "$destination" == /*.app ]] || { print -u2 "MAC_HAPTICS_APP_PATH must be an absolute .app path"; exit 1; }
# Build and sign before replacing the previous app.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/Mac Haptics Station.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/bin/zsh NativeBridge/build-payload.sh "$app/Contents/Resources/XHaptics"
cp MacHapticsStation/Info.plist "$app/Contents/Info.plist"
cp Vendor/OJD/LICENSE-MIT "$app/Contents/Resources/OpenJoystickDriver-LICENSE-MIT.txt"

# Copy the app icon when present (regenerate with assets/make-icon.swift).
icon="MacHapticsStation/AppIcon.icns"
if [[ -f "$icon" ]]; then
  cp "$icon" "$app/Contents/Resources/AppIcon.icns"
fi

# Compile every Swift source under MacHapticsStation/.
sources=(MacHapticsStation/MacHapticsStationApp.swift
         MacHapticsStation/Core/**/*.swift
         MacHapticsStation/MainUI/*.swift
         MacHapticsStation/Wizard/*.swift
         MacHapticsStation/Support/*.swift)

swiftc -parse-as-library -O \
  -target arm64-apple-macosx14.2 \
  -framework SwiftUI -framework AppKit -framework GameController -framework IOKit \
  "${sources[@]}" \
  -o "$app/Contents/MacOS/MacHapticsStation"

codesign -s - -f "$app"
[[ -s "$app/Contents/Resources/XHaptics/xinput1_4.dll" ]] || { print -u2 "Missing Windows XInput bridge output"; exit 1; }
rm -rf "$destination"
mv "$app" "$destination"
print "$destination"
