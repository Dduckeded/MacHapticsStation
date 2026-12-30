#!/bin/zsh
# Reproducible build of the minimal LGPL ffmpeg binary bundled as
# Resources/payloads/ffmpeg-audio-minimal (see docs/NOTICE-ffmpeg.md).
#
# Purpose: decode Ogg/Vorbis, FLAC and WAV audio to 48 kHz mono WAV for the
# enhanced engine's offline trainer (Core/Profile/FeatureTrainer.swift runs
# `ffmpeg -i in -ar 48000 -ac 1 -f wav out`). The full evermeet build is
# 82 MB and GPLv3; this minimal build is ~1.7 MB and LGPL-2.1-or-later.
#
# Requirements: Xcode command line tools (clang, make) on an arm64 Mac.
# Usage: zsh build-ffmpeg-minimal.sh [output-dir]   (default: script dir)
set -eu
cd "${0:A:h}"

version="9.1"                       # current stable release, ffmpeg.org
tarball="ffmpeg-${version}.tar.xz"
url="https://ffmpeg.org/releases/${tarball}"
out="${1:-.}"
work=$(mktemp -d "${TMPDIR:-/tmp}/mhs-ffmpeg-build.XXXXXX")
trap 'rm -rf "$work"' EXIT

print "Downloading ffmpeg ${version} source…"
curl -fSL -o "$work/$tarball" "$url"
tar -xf "$work/$tarball" -C "$work"
cd "$work/ffmpeg-${version}"

print "Configuring minimal LGPL build…"
# --disable-everything starts from zero; the explicit enables below are the
# complete feature set: file protocol, ogg/flac/wav demuxers, vorbis/flac/
# pcm_s16le decoders, wav muxer + pcm_s16le encoder, and the aresample
# filter chain required for `-ar 48000 -ac 1` conversion.
# --disable-gpl --disable-version3 keep the binary LGPL-2.1-or-later.
./configure \
  --disable-everything \
  --disable-gpl \
  --disable-version3 \
  --disable-doc \
  --disable-debug \
  --disable-autodetect \
  --enable-small \
  --enable-protocol=file \
  --enable-demuxer=ogg,flac,wav \
  --enable-decoder=vorbis,flac,pcm_s16le \
  --enable-muxer=wav \
  --enable-encoder=pcm_s16le \
  --enable-filter=aresample,aformat,anull \
  --arch=arm64 \
  --target-os=darwin

print "Building…"
make -j"$(sysctl -n hw.ncpu)"

print "Verifying: decode real audio to 48 kHz mono WAV…"
# The minimal build has no lavfi/sine source (disabled with everything else),
# so feed it a real file: any system sound via afconvert, plus a real-world
# Ogg when one is available (SuperTuxKart ships many).
afconvert -f WAVE -d LEI16@48000 -c 1 /System/Library/Sounds/Glass.aiff "$work/glass.wav"
./ffmpeg -hide_banner -loglevel error -y \
  -i "$work/glass.wav" -ar 48000 -ac 1 -f wav "$work/roundtrip.wav" \
  || { print -u2 "WAV round-trip decode failed"; exit 1; }
if [[ -d /Applications/SuperTuxKart.app ]]; then
  ogg=$(find /Applications/SuperTuxKart.app -name '*.ogg' | head -1)
  [[ -n "$ogg" ]] && ./ffmpeg -hide_banner -loglevel error -y \
    -i "$ogg" -ar 48000 -ac 1 -f wav "$work/stk.wav" \
    || { print -u2 "Ogg decode failed"; exit 1; }
fi

print "License check (must say LGPL version 2.1 or later):"
./ffmpeg -version | head -4

mkdir -p "$out"
cp ffmpeg "$out/ffmpeg-audio-minimal"
chmod 755 "$out/ffmpeg-audio-minimal"
print "Done: $out/ffmpeg-audio-minimal ($(ls -l "$out/ffmpeg-audio-minimal" | awk '{print $5}') bytes)"
