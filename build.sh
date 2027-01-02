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

# Self-contained engine payloads: the minimal LGPL ffmpeg binary and the OJD
# app zip (see docs/NOTICE-ffmpeg.md). The .app carries them so installs never
# need the network in the normal path.
payloads="Resources/payloads"
if [[ -d "$payloads" ]]; then
  mkdir -p "$app/Contents/Resources/payloads"
  cp -R "$payloads"/. "$app/Contents/Resources/payloads/"
  [[ -e "$app/Contents/Resources/payloads/ffmpeg-audio-minimal" ]] || { print -u2 "Missing bundled payload: ffmpeg-audio-minimal"; exit 1; }
  ls "$app/Contents/Resources/payloads"/ojd-*.zip >/dev/null 2>&1 || { print -u2 "Missing bundled payload: ojd-<version>.zip"; exit 1; }
  # The bundled pre-pruned Wine payload lives outside git (100MB file limit);
  # it ships as the release asset below. Download it on demand for dev builds.
  if ! ls "$app/Contents/Resources/payloads"/wine-staging-*-pruned.tar.xz* >/dev/null 2>&1; then
    wine_payload_url="https://github.com/Dduckeded/MacHapticsStation/releases/download/build-deps/wine-staging-11.20-pruned.tar.xz"
    print "downloading bundled Wine payload from release asset…"
    if curl -fL --retry 3 -o "$payloads/wine-staging-11.20-pruned.tar.xz" "$wine_payload_url"; then
      cp "$payloads/wine-staging-11.20-pruned.tar.xz" "$app/Contents/Resources/payloads/"
    else
      rm -f "$payloads/wine-staging-11.20-pruned.tar.xz"
      print -u2 "warning: no bundled Wine payload — Wine installs will download from GitHub"
    fi
  fi
else
  print -u2 "warning: Resources/payloads/ not found — the app will fall back to downloads"
fi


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
  -framework SwiftUI -framework AppKit -framework GameController -framework IOKit -framework IOBluetooth \
  -framework CoreHaptics -framework ForceFeedback \
  "${sources[@]}" \
  -o "$app/Contents/MacOS/MacHapticsStation"

codesign -s - -f "$app"
[[ -s "$app/Contents/Resources/XHaptics/xinput1_4.dll" ]] || { print -u2 "Missing Windows XInput bridge output"; exit 1; }
rm -rf "$destination"
mv "$app" "$destination"
print "$destination"
