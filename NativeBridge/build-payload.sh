#!/bin/zsh
set -eu
src="${0:A:h}"
payload="${1:?usage: build-payload.sh <absolute output directory>}"
[[ "$payload" == /* ]] || { print -u2 "Bridge output must be an absolute path"; exit 1; }
linker="${LLD_LINK:-lld-link}"
command -v "$linker" >/dev/null || {
  print -u2 "The Windows XInput DLL needs LLD (brew install lld, or set LLD_LINK)."
  exit 1
}
mkdir -p "$payload"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

xcrun clang -arch arm64 -mmacosx-version-min=14.2 -fobjc-arc -O2 -Wall \
  -framework Foundation -framework IOKit -framework IOUSBHost \
  "$src/xinput-bridge.m" -o "$payload/xinput-bridge"
xcrun clang -arch x86_64 -mmacosx-version-min=14.2 -dynamiclib -fobjc-arc -O2 -Wall \
  -framework Foundation -framework CoreAudio -install_name @rpath/fd-loopback.so \
  -Wl,-rpath,@loader_path "$src/bridge.m" "$src/TapScope.m" -o "$payload/winecoreaudio.so"
# No Windows SDK or C runtime is needed: the DLL imports only these Win32 APIs.
xcrun clang -target x86_64-pc-windows-msvc -O2 -Wall -ffreestanding -fno-stack-protector \
  -c "$src/xinput1_4.c" -o "$stage/xinput1_4.obj"
"$linker" /lib /machine:x64 "/def:$src/kernel32-imports.def" "/out:$stage/kernel32.lib"
"$linker" /dll /machine:x64 /nodefaultlib /entry:DllMain "/def:$src/xinput1_4.def" \
  "/out:$payload/xinput1_4.dll" "/implib:$stage/xinput1_4.lib" "$stage/xinput1_4.obj" "$stage/kernel32.lib"
/usr/bin/codesign -s - -f "$payload/xinput-bridge" "$payload/winecoreaudio.so"
[[ -s "$payload/xinput1_4.dll" ]] || { print -u2 "Missing Windows XInput bridge output"; exit 1; }
cp "$src/prune-wine.sh" "$payload/prune-wine.sh"
# Applied by EngineInstaller to the freshly extracted Wine tree; see
# winebus-patch/README.md.
cp "$src/winebus-patch/patch-winebus.sh" "$payload/patch-winebus.sh"
cp "$src/LICENSE" "$payload/FlydigiLoopback-LICENSE.txt"
