#!/bin/zsh
# Mac Haptics Station — Wine Staging 11.20 winebus.so vendor-HID patch.
#
# Upstream Wine's macOS IOHID backend (dlls/winebus.sys/bus_iohid.c, unchanged
# in 11.18/11.19/11.20) only creates hidraw devices for GENERIC-desktop
# (usage page 1) joystick/gamepad interfaces. Controllers that expose their
# force-feedback / configuration interfaces on vendor-defined usage pages
# (>= 0xFF00) are dropped with "Ignoring HID device ...: not a joystick or
# gamepad", so the xHaptics engine never sees them.
#
# This patch makes winebus accept usage pages >= 0xFF00 as hidraw. It is
# controller-agnostic: the check is on the HID usage page only, with no
# vendor/product filter, so it applies to every pad that exposes vendor
# pages — Flydigi APEX 6 (0xFFA0/0xFFEE), Xbox Wireless Controller,
# 8BitDo, GameSir, etc. See README.md next to this script for the
# disassembly, offsets, and the coverage decision.
#
# The patch is a deterministic byte patch at fixed offsets, guarded by the
# exact sha256 of the stock Gcenx Wine Staging 11.20 winebus.so. If the
# module does not match (e.g. a future Wine bump), nothing is modified and
# the script exits 2 so callers can warn and keep the stock module.
#
# Verification is byte-based, NOT whole-file sha256: after patching, the
# module is re-signed ad hoc with `codesign -f -s -`, and the resulting
# signature blob is NOT byte-reproducible across macOS / Xcode CLT versions
# (observed in the wild: the same patch bytes hash to 35f546ef… on the dev
# machine and 9d68b50f… on a user machine). A module therefore counts as
# "patched" iff all 6 patch sites contain the expected bytes and its code
# signature verifies — the patch bytes themselves are deterministic.
#
# usage: patch-winebus.sh <path/to/winebus.so>
# exit:  0  module patched now, or was already patched
#        1  unexpected failure (module restored to stock)
#        2  stock module not recognized (version guard); nothing changed

set -eu
set -o pipefail

if [[ $# -ne 1 ]]; then
  print -u2 -- "usage: patch-winebus.sh <winebus.so>"
  exit 1
fi
file="$1"
[[ "$file" == /* ]] || file="${PWD}/${file}"

stock_sha="003fa5eb84c9854667b57c71b7203ec75b512a302393473de28879b11ef315a6"
stock_size=85168

if [[ ! -f "$file" ]]; then
  print -u2 -- "patch-winebus: not a regular file: $file"
  exit 1
fi
if [[ "${file:t}" != "winebus.so" ]]; then
  # codesign derives the signature identifier from the file name; keep the
  # module name stable so the ad-hoc signature stays verifiable.
  print -u2 -- "patch-winebus: file must be named winebus.so: $file"
  exit 1
fi

# (offset, replacement bytes as hex) — semantics documented in README.md.
# File offsets equal virtual addresses: __TEXT vmaddr 0, file offset 0.
patches=(
  "0xadb  e920b8000090909090"
  "0xc87  e9b4b6000090909090"
  "0xd1e  e95db60000"
  "0xc300 440fb775d4664181fe00ff730c664183fe0174054530f6eb0341b601e9c847ffff"
  "0xc340 664181fe00ff730b4584e60f84064affff9090e93849ffff"
  "0xc380 664181fe00ff730b4584e60f84c649ffff9090e98b49ffff"
)

# Print `len` bytes at decimal file offset `off` as lowercase hex.
# (xxd -p wraps long output; strip the line breaks.)
hex_at() {
  /usr/bin/xxd -s "$2" -l "$3" -p "$1" | tr -d ' \n'
}

# True iff every patch site in `$1` already contains the expected bytes.
# This identifies an already-patched module regardless of its whole-file
# sha256, because the ad-hoc code signature varies per macOS/CLT version.
patch_sites_present() {
  local entry offset hex
  for entry in "${patches[@]}"; do
    offset="${entry%% *}"; offset="$((16#${offset#0x}))"
    hex="${entry##* }"
    if [[ "$(hex_at "$1" "$offset" "$(( ${#hex} / 2 ))")" != "$hex" ]]; then
      return 1
    fi
  done
  return 0
}

# Already patched? The patch sites carry the proof; the file's whole-file
# hash is irrelevant here (signature blob differs per machine).
if patch_sites_present "$file"; then
  print -r -- "patch-winebus: already patched (all patch sites verified)"
  exit 0
fi

sha() { /usr/bin/shasum -a 256 "$1" | awk '{print $1}' }

current="$(sha "$file")"
size="$(stat -f %z "$file")"
if [[ "$current" != "$stock_sha" || "$size" != "$stock_size" ]]; then
  print -u2 -- "patch-winebus: refusing to patch: sha256 $current (size $size) does not"
  print -u2 -- "match the pinned Wine Staging 11.20 stock module ($stock_sha, $stock_size bytes)."
  print -u2 -- "A future Wine bump needs re-derived offsets — see NativeBridge/winebus-patch/README.md."
  exit 2
fi

# Keep the stock module next to the patched one, like the live engine tree.
backup="${file}.orig"
if [[ ! -f "$backup" ]]; then
  cp -p "$file" "$backup"
fi

for entry in "${patches[@]}"; do
  offset="${entry%% *}"; offset="${offset#0x}"
  hex="${entry##* }"
  printf '%s' "$hex" | /usr/bin/xxd -r -p \
    | /bin/dd of="$file" bs=1 seek="$((16#$offset))" conv=notrunc status=none
done

# The byte changes invalidate the stock signature; re-sign ad hoc. The
# signature blob is machine-dependent (macOS/CLT version), so the result is
# verified below by patch-site bytes + signature validity, never by
# whole-file sha256.
/usr/bin/codesign -f -s - "$file" >/dev/null

if ! patch_sites_present "$file"; then
  cp -p "$backup" "$file"
  print -u2 -- "patch-winebus: verification failed (patch sites do not match after patching);"
  print -u2 -- "restored the stock module from $backup"
  exit 1
fi
if ! /usr/bin/codesign --verify "$file" >/dev/null 2>&1; then
  cp -p "$backup" "$file"
  print -u2 -- "patch-winebus: verification failed (ad-hoc code signature invalid after patching);"
  print -u2 -- "restored the stock module from $backup"
  exit 1
fi
print -r -- "patch-winebus: patched OK (patch sites + code signature verified); stock copy kept at ${backup:t}"
