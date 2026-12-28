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
  The launcher consumes the live mapping and never changes the selected persona.
- Foreground per-app profiles: games start through async `NSWorkspace` with normal foreground
  activation. OJD itself matches already-enabled app-scoped profiles to the frontmost app.
  The bridge distinguishes enabled app-scoped profiles from inactive ones.

## Bridge and boundaries

The upstream UI calls `ApplicationServiceClient` on a per-user Unix RPC socket. We use the
shipped signed host's equivalent CLI calls: `ojd virtual show --json` before launch and
`ojd profile list --json` after opening. The executable selects CLI mode when invoked as `ojd`;
the launcher uses a temporary symlink and doesn't install a command-line tool or start OJD.
The signed service owns user-space `IOHIDUserDevice` publishing and, when needed, the
entitled DriverKit user client. The Xbox USB extension is optional transport in 0.9.3,
not the virtual-pad publisher. Mac Haptics Station does not open it or submit extension requests.

Explicit `ojd profile activate` and its app/endpoint equivalents write `ActiveProfiles.plist`
and other profile state, so the launcher does not invoke them. There is no read-only activation
API upstream; an inactive profile must be enabled in OJD before foreground selection can apply it.
The app and extension versions are reported separately. On the verification Mac, both report
`0.6.0-alpha.1` (registered dext build `1.19.64`, active/enabled, legacy config `v1alpha1`).
That host is outside the tested CLI contract, so the launcher skips integration and still opens games.
An inactive or unreachable compatible service is also nonfatal. A running game's environment
cannot be changed by opening its bundle again.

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
