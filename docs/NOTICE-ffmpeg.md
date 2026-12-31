# NOTICE — ffmpeg binary (enhanced engine 强化引擎)

Mac Haptics Station **bundles a minimal LGPL-configured ffmpeg build** so the
enhanced engine's offline analyzer can decode Ogg/Vorbis and FLAC audio that
AVFoundation cannot read — without downloading anything at install time.

## What the bundled build can and cannot decode

* **Decodes**: Ogg/Vorbis (`.ogg`, `.oga`), FLAC (`.flac`), and WAV/PCM
  (`.wav`, `.caf`, `.aiff`/`.aif`, `.mp3`, `.m4a` go through AVFoundation).
* **Wwise `.wem` — PCM only, best-effort**: the bundled build has **no Wwise
  WEM demuxer**. A `.wem` file is a RIFF/WAVE variant; the plain `wav`
  demuxer happens to read **PCM-based WEMs** (plain integer PCM in a RIFF
  container), so those decode. **Wwise Vorbis WEMs — audio format tag
  `0xFFFF`, the kind modern Wwise games actually ship, e.g. every `.wem` in
  Control Ultimate Edition — are NOT decodable** by this build (no Wwise
  Vorbis codec, no `wem` demuxer). The analyzer attempts them, counts each
  failure as a skipped file in its status line, and continues. Decoding
  Wwise Vorbis WEMs would require a ww2ogg-style remux and a different
  ffmpeg build; that is a separate future task.
* The full ffmpeg system/evermeet builds have the same limitation for
  fmt-tag-`0xFFFF` WEMs unless they were compiled with a Wwise demuxer.

## Bundled build (the normal path)

* File: `Resources/payloads/ffmpeg-audio-minimal` (~1.7 MB, arm64 Mach-O),
  shipped inside the app at `Contents/Resources/payloads/`.
* Version: **ffmpeg 9.1** (current stable from ffmpeg.org).
* Configuration (see `Resources/payloads/build-ffmpeg-minimal.sh` — the exact,
  reproducible build script):

  ```
  ./configure --disable-everything --disable-gpl --disable-version3 \
    --disable-doc --disable-debug --disable-autodetect --enable-small \
    --enable-protocol=file \
    --enable-demuxer=ogg,flac,wav \
    --enable-decoder=vorbis,flac,pcm_s16le \
    --enable-muxer=wav --enable-encoder=pcm_s16le \
    --enable-filter=aresample,aformat,anull \
    --arch=arm64 --target-os=darwin
  ```

  Feature set: `file` protocol; ogg/flac/wav demuxers; native vorbis/flac/
  pcm_s16le decoders; wav muxer + pcm_s16le encoder; the aresample filter
  chain needed for the trainer's `ffmpeg -i in -ar 48000 -ac 1 -f wav out`.
* License: **LGPL-2.1-or-later** (`./configure` reports "LGPL version 2.1 or
  later"; no GPL components, no `--enable-version3` libraries, no external
  codec libraries are compiled in).

### LGPL compliance

We comply with the LGPL-2.1-or-later terms by:

* bundling only the ffmpeg binary built with the LGPL configuration above;
* providing the **exact build script** (`Resources/payloads/build-ffmpeg-minimal.sh`)
  and the **upstream source tarball URL**
  (<https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz>), which together reproduce
  the binary from source;
* naming the upstream copyright holder: FFmpeg is Copyright (c) the FFmpeg
  developers — see <https://ffmpeg.org/legal.html> for the licensing FAQ;
* not stripping or replacing the binary's embedded license identification
  (`ffmpeg -version` prints the configuration and copyright).

## Resolution order (`Core/EnhancedEngine/FFmpegManager.swift`)

1. the bundled minimal build, extracted at adaptive-engine install time into
   `~/Library/Application Support/MacHapticsStation/payloads/ffmpeg-audio-minimal`
   (first priority; the normal path never downloads);
2. an existing binary — our managed evermeet copy
   (`…/MacHapticsStation/ffmpeg/ffmpeg`) or a system install (`PATH`,
   `/opt/homebrew/bin/ffmpeg`, `/usr/local/bin/ffmpeg`) — used as-is, never
   modified;
3. **last resort only**: the evermeet.cx download below, used only when no
   binary exists at all AND the app bundle carries no payload (e.g. dev
   builds run from a checkout).

## Fallback build (evermeet.cx — dev builds only)

* Source: <https://evermeet.cx/ffmpeg/> — static macOS builds by Helmut K.
  Czerny ("tessus").
* Version: **ffmpeg 9.1** (`ffmpeg version 9.1-tessus`).
* Direct download (fallback path only):
  <https://evermeet.cx/ffmpeg/ffmpeg-9.1.zip> (~26 MB zip, ~82 MB binary)
* Architecture: the evermeet builds are **x86_64** static binaries; on
  Apple Silicon they run through Rosetta 2. The post-install
  `ffmpeg -version` verification fails cleanly when Rosetta is missing, and
  the app degrades gracefully (fewer decodable formats, no crash).

### Fallback license

The pinned evermeet.cx build is configured with `--enable-gpl
--enable-version3` (plus GPL-only libraries such as libx264/libx265), so the
**binary is licensed under the GPLv3** (FFmpeg core is LGPL-2.1-or-later;
enabling GPL components and `--enable-version3` makes the combined binary
GPLv3). We comply by:

* never bundling or redistributing the evermeet binary inside Mac Haptics
  Station — it is only ever downloaded from evermeet.cx on the user's
  machine, and kept out of the git repository (`.gitignore`);
* pointing users at the source page (<https://evermeet.cx/ffmpeg/>) and this
  notice, which names the build, its version and its license.
