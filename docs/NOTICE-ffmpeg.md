# NOTICE — ffmpeg binary (enhanced engine 强化引擎)

Mac Haptics Station does **not** bundle ffmpeg. The enhanced engine's offline
analyzer uses an ffmpeg binary to decode Ogg/Vorbis, FLAC and best-effort
Wwise `.wem` audio that AVFoundation cannot read. The binary is resolved at
install time by `Core/EnhancedEngine/FFmpegManager.swift`:

1. our managed copy at
   `~/Library/Application Support/MacHapticsStation/ffmpeg/ffmpeg` (preferred
   when newest, replaced with a dated backup when older than the pinned
   build),
2. an existing system install (`PATH`, `/opt/homebrew/bin/ffmpeg`,
   `/usr/local/bin/ffmpeg`) — used directly when new enough; Homebrew-owned
   copies may be upgraded via `brew upgrade ffmpeg` (best effort, never
   forced); manual installs are never touched.

## Pinned build

* Source: <https://evermeet.cx/ffmpeg/> — static macOS builds by Helmut K.
  Czerny ("tessus").
* Version: **ffmpeg 9.1** (`ffmpeg version 9.1-tessus`)
* Direct download used at install time:
  <https://evermeet.cx/ffmpeg/ffmpeg-9.1.zip> (~26 MB zip, ~82 MB binary)
* Architecture: the evermeet builds are **x86_64** static binaries; on
  Apple Silicon they run through Rosetta 2. The post-install
  `ffmpeg -version` verification fails cleanly when Rosetta is missing, and
  the app degrades gracefully (fewer decodable formats, no crash).

## License

The pinned evermeet.cx build is configured with `--enable-gpl
--enable-version3` (plus GPL-only libraries such as libx264/libx265), so the
**binary is licensed under the GPLv3** (FFmpeg core is LGPL-2.1-or-later;
enabling GPL components and `--enable-version3` makes the combined binary
GPLv3). We comply by:

* never bundling or redistributing the binary inside Mac Haptics Station —
  it is downloaded from evermeet.cx at install time, on the user's machine,
  and kept out of the git repository (`.gitignore`);
* pointing users at the source page (<https://evermeet.cx/ffmpeg/>) and this
  notice, which names the build, its version and its license.

FFmpeg is Copyright (c) the FFmpeg developers — see
<https://ffmpeg.org/legal.html> for the upstream licensing FAQ.
