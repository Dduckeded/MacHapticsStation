# X-Haptics bridge payload

`bridge.m`, `xinput-bridge.m`, `xinput1_4.c`, `xinput1_4.def`, and the pruning
allowlist come from FlydigiLoopback (`9f73668`), copyright the FlydigiLoopback
authors, under [CC BY-NC 4.0](LICENSE). The pruning script requires an explicit
Wine directory and protects Wine's NLS data. The official setup launcher is
32-bit even though the engine is 64-bit, so pruning leaves the 32-bit Wine
modules in place until the setup and post-install `wineboot` are done.

`build.sh` calls `build-payload.sh` to compile the arm64 HID bridge and the
x86_64 Wine CoreAudio library with Apple clang, and cross-compiles the
companion Windows x64 XInput DLL with Clang and LLD. The DLL links only the
Win32 APIs it uses; it needs no Windows SDK or C runtime. The app ships these
bridge files and the pruning script in `Contents/Resources/XHaptics`. Installation copies them into the
station's engine root or prefix; no compiler or FlydigiLoopback installation
is needed at runtime.

The CoreAudio bridge loads the unmodified Wine backend as
`coreaudio-original.so`. Its ABI is tied to the selected Wine builds. The HID
bridge reads the virtual Xbox controller exposed by OpenJoystickDriver for
APEX 6 input; this engine installer does not install or manage that driver.

`TapScope.m` (compiled into `winecoreaudio.so`) scopes the loopback tap: by
default it captures the global mix, but while Mac Haptics Station has a game
running it captures only that game's audio. Station writes
`Engine/tap-process.json` (`pid`, `bundleID`, `updatedMs`) next to the engine
install (path overridable via the `FD_TAP_STATE` environment variable); the
bridge polls it about once a second, resolves the PID to its HAL process
object (`kAudioHardwarePropertyTranslatePIDToProcessObject`), verifies the
bundle ID against PID reuse, and hot-swaps the aggregate device's tap list
between a global and a per-process `CATapDescription` without destroying the
aggregate — the engine's open stream keeps its UID across the swap. An
absent, cleared, or stale file falls back to the global mix. The state-file
contract and the swap are verified offline by `tests/tap-scope-test.m`
(dev-only, not shipped): `xcrun clang -arch arm64 -fobjc-arc -framework
Foundation -framework CoreAudio -framework AppKit TapScope.m
tests/tap-scope-test.m -o /tmp/tap-scope-test && /tmp/tap-scope-test`.
