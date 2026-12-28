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
