# OpenJoystickDriver launcher port

Source: [OpenJoystickDriver 0.9.3][release], the latest upstream release and GitLab `main` at
`ada0ff1d2ddcd72ca566f118eba296dc2d45f169` (2026-12-25). Upstream `LICENSE`, `LICENSE-MIT`
and `LICENSE-APACHE` confirm **MIT OR Apache-2.0**. Releases through 0.6.2 remain MPL-2.0;
upstream also retains MPL coverage for applicable outside contributions. This port uses MIT
for the adapted SDL launch logic and carries the upstream notice in `Vendor/OJD/LICENSE-MIT`.
No code from the installed legacy app was copied.

## What shipped

- Game discovery: Spotlight and common app/library folders; manually selected bundles via the
  model or a Station-local `Launcher.plist`. With `manualGames` set to an array of dictionaries
  containing an absolute `path` and optional `name`, the next scan picks them up. The scan lists
  playable macOS bundles, not Windows `.exe` files or Steam games without a stand-alone bundle.
- Engine hints: one HID snapshot for the Flydigi USB/Bluetooth vendor IDs plus the configured
  X-Haptics installation; Enhanced profiles match their decoded game ID/name to the app's bundle
  ID, bundle name or the profile builder's slug.
- OJD-style per-app launch settings: bundle-ID or executable-path keys, arguments, environment,
  SDL mapping lines and optional Apple GameController hints. The UI exposes the SDL backend per
  game and whether to pass OJD mappings. The arguments/environment are file-configurable.
  `Settings.plist` is a `Settings` document in `openjoystickdriver/v1alpha7` format; both files
  are stored only under `~/Library/Application Support/MacHapticsStation/launcher/`.
- Virtual personas recognized through the host: `SDLCompatible`, `Generic`,
  `GameControllerCompatible`, `InControlCompatible` (DualShock 4), and `DualSenseCompatible`.
  Per-game persona selection is supported: non-automatic backends apply `ojd virtual set`
  before the game opens and `.auto` resets to OJD's automatic selection; overrides Station
  applied itself are recorded so `.auto` never clears a persona the user set in OJD directly.
- Foreground per-app profiles: games start through async `NSWorkspace` with normal foreground
  activation. OJD itself matches already-enabled app-scoped profiles to the frontmost app.
  The bridge distinguishes enabled app-scoped profiles from inactive ones.

## Bridge and boundaries

The upstream UI calls `ApplicationServiceClient` on a per-user Unix RPC socket. We use the
shipped signed host's equivalent CLI calls: `ojd virtual show --json` before launch and
`ojd profile list --json` after opening. The executable selects CLI mode when invoked as `ojd`;
the launcher uses a temporary symlink and doesn't install a command-line tool. After a fresh
install or upgrade, `OJDUpdater` runs `ojd service start` so the RPC service is accepting
requests; ordinary launches still do not start OJD themselves.
The signed service owns user-space `IOHIDUserDevice` publishing and, when needed, the
entitled DriverKit user client. The Xbox USB extension is optional transport in 0.9.3,
not the virtual-pad publisher. Mac Haptics Station does not open it or submit extension requests.

Explicit `ojd profile activate` and its app/endpoint equivalents write `ActiveProfiles.plist`
and other profile state, so the launcher does not invoke them. There is no read-only activation
API upstream; an inactive profile must be enabled in OJD before foreground selection can apply it.
The app and extension versions are reported separately. Installation detection reads
`Contents/Info.plist` (and the dext's plist) directly instead of `Bundle(url:)`: Foundation
caches bundle metadata by path, and an app replaced in place by the updater would otherwise keep
reporting the old version until process restart. An inactive or unreachable compatible service
is also nonfatal. A running game's environment cannot be changed by opening its bundle again.

## OJD auto-updater (`Core/GameLauncher/OJDUpdater.swift`)

The verification Mac originally ran `0.6.0-alpha.1`, outside the bridge's 0.9 CLI contract, so
`GameLauncherModel.scanGames()` now installs a missing OJD or upgrades an outdated install in
place before reporting status (statusText only; one automatic attempt per model lifetime;
skipped while a game is launching). Launching a game whose persona is not `.off` retries the
same setup if OJD is still missing or outdated. A newer family (e.g. `0.10`) is never
downgraded, and a same-or-newer usable install is left alone. `OJDUpdater.forceUpdate`
reinstalls regardless; `setupIfNeeded` is the no-op-when-current variant used by the model.

- Version discovery: constants at the top (`pinnedVersion = 0.9.3`, GitLab project path, DMG
  permalink template). The GitLab releases API is queried for the newest tag of the pinned `0.9`
  family (≥ pinned); any network/parse failure falls back to the pinned constants. Bump
  `pinnedVersion` when the bridge contract moves to a new release or family.
- Download: URLSession download task modeled on `Core/XHapticsInstaller`'s fetchers — byte-level
  progress (200 ms throttle), streamed to disk, https-only redirects, 3 attempts, atomic move.
  The archive lands in `~/Library/Application Support/MacHapticsStation/ojd-update/` (never in
  git) and is reused across retries; it is validated by expected size (HEAD request) and the
  512-byte UDIF `koly` trailer.
- Install: quit the running app (`osascript -e 'quit app "OpenJoystickDriver"'`, 8 s grace, then
  TERM/KILL fallback — no-op when nothing runs); move the old app to a dated backup under
  `~/Library/Application Support/MacHapticsStation/ojd-backup/` when one exists; `ditto` the
  new app to `/Applications` (preserves symlinks, xattrs and the code signature; same path as
  a drag-install of the bundled `.app` — there is no separate OJD installer package);
  `codesign --verify`. Any failure after the backup restores the previous version, so the user
  is never left without an install. `~/Library/Application Support/OpenJoystickDriver/` is
  never touched — the new app manages its own configuration. The copy is unprivileged, matching
  the existing upgrade path (`/Applications` is group-writable for admin users). After the
  copy, `ojd service start` opens the host in the background.
- DriverKit approval is never bypassed. When the registered Xbox USB dext build does not match
  the newly bundled one, the outcome's status names where to approve: 系统设置 → 通用 → 登录项与扩展
  （或 隐私与安全性 → 系统扩展）. The virtual gamepad itself is user-space and needs no approval.

### Verification (2026-12-29, real run on this Mac)

- Real update via a /tmp CLI harness built from the GameLauncher sources: `/Applications/
  OpenJoystickDriver.app` went `0.6.0-alpha.1` → `0.9.3` in ~11.0 s total (API+HEAD ~2.8 s,
  17.4 MB download ~2.1 s, mount ~2.6 s, ditto+codesign ~3.3 s, verify ~0.6 s). Backup:
  `~/Library/Application Support/MacHapticsStation/ojd-backup/OpenJoystickDriver-0.6.0-alpha.1-
  2026-12-29-192212.app`. Post-install detection: version `0.9.3`, bridge `compatible = true`.
- Dext: the registered `com.openjoystickdriver.XboxUSBDevice` moved `0.6.0-alpha.1/1.19.64` →
  `0.9.3/1.45.64` `[activated enabled]` on the new app's first launch without any manual
  approval (same-team upgrade of an already-approved extension), so no owner action was needed;
  the updater still surfaces the System Settings hint whenever a re-approval would be required.
- Live bridge against the running 0.9.3 service: `virtual show` answers (`v1alpha7` envelope;
  personas SDLCompatible/Generic/GameControllerCompatible/InControlCompatible/
  DualSenseCompatible) and `profile list` answers (one existing global, inactive
  "Flydigi APEX 6" profile for controller `37D7:2502`). Launch path verified end-to-end with
  Chess: `prepareLaunch` (correctly reports no virtual pads while no controller is attached),
  foreground `NSWorkspace.openApplication` with the prepared environment (com.apple.Chess
  launched, pid observed), then `profileStatus` after launch (nil — no app-scoped profile,
  as none is configured; the global APEX 6 profile is inactive and must be enabled in OJD
  itself, which the launcher never changes).
- The APEX 6 itself was NOT enumerable during verification: no `0x37D7` device on the USB bus
  (only hubs, EarPods, a mouse, a keyboard and a capture card), and the paired "Flydigi Dinput"
  Bluetooth entry was disconnected and unreachable (`IOBluetoothDevice.openConnection` page
  timeout). Virtual-device state for the pad could therefore not be exercised; with the pad
  attached and powered, `virtual show` will list it and `prepareLaunch` will pass its SDL
  mapping to games.


## Deferred upstream features

- Controller drivers and catalogs, raw USB/Bluetooth/GATT, DriverKit approval/lifecycle,
  virtual HID publishing and feedback (rumble, lights, player LEDs, adaptive triggers).
- Persona creation/selection and per-controller/device overrides; remapping profile authoring and
  import/export, bindings, chords, sequences, layers, macros, motion and output policies (physical
  input sharing/seizing and virtual passthrough/mapped output). The host continues to run its own
  existing configuration.
- Input test, calibration/dead zones, worn-controller compensation, disconnect/pause policies;
  login items, menu/Dock, notifications and updates; SDK grants/feed, mods and network controllers.
- Executable/Steam `%command%` wrappers and an in-app editor for custom arguments, environment
  and manual entries. The backend manual-entry methods are available to a file-picker UI.

[release]: https://gitlab.com/xte/openjoystickdriver/OpenJoystickDriver/-/releases/0.9.3
