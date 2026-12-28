#!/bin/zsh
# Build Mac Haptics Station into /Applications (same pattern as
# FlydigiLoopback/MacSpaceStation/build.sh — plain swiftc, no Xcode project).
set -eu
cd "${0:A:h}"

app="/Applications/Mac Haptics Station.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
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
print "$app"
