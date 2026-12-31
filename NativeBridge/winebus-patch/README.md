# Wine 11.20 `winebus.so` vendor-HID patch (hidraw for usage pages ≥ 0xFF00)

Upstream Wine (verified against wine-mirror wine-11.20 `dlls/winebus.sys/bus_iohid.c`;
11.18 and 11.19 are identical here) only creates hidraw devices for HID interfaces
whose primary usage page is GENERIC (1) with a joystick/gamepad usage. Controllers
that expose their force-feedback / configuration interfaces on **vendor-defined
usage pages (≥ 0xFF00)** are dropped with
`Ignoring HID device (vid …, pid …): not a joystick or gamepad`, so the xHaptics
engine never sees those interfaces (`hid.connected: false`, no rumble motor config).

The owner's reference install (`~/Library/Application Support/FlydigiMac/`, Whisky
Wine 11.19) works because its `winebus.so` carries an equivalent binary patch.
**Upstream has not fixed this in any release** — the capability comes from the
patch, not from the Wine version.

## Patch semantics

`handle_DeviceMatchingCallback` computes `r14b = (usagePage == 1)` and later
`r12b = joystick-or-gamepad`; `testb %r12b, %r14b` gates hidraw creation. The
patch makes usage pages ≥ 0xFF00 (vendor-defined) always accepted:

- Site 1 @ `0xadb` (was `cmpw $1,-0x2c(%rbp); sete %r14b`) → `jmp` cave 1
- Site 2 @ `0xc87` (was `testb %r12b,%r14b; je ignore`) → `jmp` cave 2
- Site 3 @ `0xd1e` (same test, second occurrence) → `jmp` cave 3
- Cave 1 @ `0xc300` (__TEXT tail padding after `__unwind_info`):

  ```asm
  movzwl -0x2c(%rbp), %r14d      ; r14 = usage page
  cmpw   $0xff00, %r14w
  jae    1f                      ; vendor page → accept
  cmpw   $0x1, %r14w
  je     1f                      ; GENERIC page → keep stock behaviour
  xor    %r14b, %r14b            ; else reject
  jmp    0xae9                   ; back (stock post-site flow)
  1: mov   $1, %r14b
  jmp    0xae9
  ```

- Caves 2/3 @ `0xc340`/`0xc380`:

  ```asm
  cmpw   $0xff00, %r14w
  jae    1f                      ; vendor page → accept, skip the test
  testb  %r12b, %r14b            ; stock joystick/gamepad check
  je     0xd57                   ; stock "ignore" path
  1: nop; nop
  jmp    <back after patched site>
  ```

File offsets equal virtual addresses (`__TEXT` vmaddr 0, file offset 0).
Net effect: `accept = (usagePage >= 0xFF00) || (usagePage == 1 && joystick-or-gamepad)`.

Verified live: `WINEDEBUG=+winebus,+hid wineboot --init` on a fresh prefix logs
`creating hidraw device 37d7:2502 with usages ffa0:0001` and `ffee:0000`
(Flydigi APEX 6), and the engine reports `hid.connected=true` with rumble motor
config writes succeeding.

## The patch is controller-agnostic (all vendors)

The acceptance rule keys on the **HID usage page only — there is no vendor or
product ID filter anywhere in the patched code** (see the disassembly above: the
only comparisons are against `0xff00` and `0x1`). Any pad whose vendor
interfaces use vendor-defined usage pages benefits, including:

- Flydigi APEX 6 (pages `0xFFA0` / `0xFFEE`) — the pad that motivated the patch
- Xbox Wireless Controller (vendor pages in the `0xFF00` class on several
  firmware versions)
- 8BitDo, GameSir, and other pads exposing vendor-defined HID interfaces

Generic-desktop (page 1) joystick/gamepad devices keep the exact stock behaviour,
so already-working controllers are unaffected.

Empirically confirmed (isolated /tmp prefix, `WINEDEBUG=+winebus,+hid wineboot
--init`, Wine tree copied out of the live engine): with the patch, hidraw nodes
were created for every vendor-page interface on the machine — `37d7:2502`
(Flydigi APEX 6, `ffa0`/`ffee`), `2b89:5865` (UGREEN, `ff00`), `2717:5111`
(Xiaomi receiver, `ffef`), `3151:5029` (IROK, `ffff`), `05ac:110b` (Apple,
`ff00`), `004c:*` (Broadcom, `ff00`) — while the stock module dropped **all** of
them ("not a joystick or gamepad", zero hidraw devices created). Page-1
gamepads (e.g. the OpenJoystickDriver virtual Xbox pad `045e:0b13`) are handled
through the SDL backend in both cases and are unaffected.

## Coverage decision: pages below 0xFF00 stay rejected

Pages below `0xFF00` that are not GENERIC-desktop joystick/gamepad (e.g.
Consumer page `0x0C`) are **still not accepted**, deliberately:

- hidraw nodes are passive file handles; creating them for every consumer /
  keyboard / LED collection would balloon the device graph for no benefit —
  the engine only talks to gamepad-class and vendor interfaces;
- the reference Whisky install's working patch also only covers ≥ `0xFF00`;
- page-1 joystick/gamepad already works in stock Wine.

Do not widen the range without evidence that a real controller needs it.

## Files

| File | sha256 | size |
| --- | --- | --- |
| `winebus-11.20-stock.so` (reference copy of the stock Gcenx Wine Staging 11.20 module) | `003fa5eb84c9854667b57c71b7203ec75b512a302393473de28879b11ef315a6` | 85168 |
| `winebus-11.20-hidraw-patched.so` (reference copy of the patched module, **as signed on the dev machine** — see the verification note below) | `35f546ef62b1551ae1ed059941e2534faa574867fb8ebe92b1eee4ae9b853e7f` | 67168 |
| `patch-winebus.sh` | deterministic patcher applied at install time | — |

The reference binaries are kept in-repo for tests and future re-derivation;
they are **not** shipped in the app payload.

## Why patch at install time (not a shipped pre-patched payload)

The installer (`Core/XHapticsInstaller/EngineInstaller.swift`) applies
`patch-winebus.sh` to the freshly extracted stock `winebus.so` right after the
Wine tree is placed, before any `wineboot`. Trade-off vs shipping the patched
binary as payload (like OJD/ffmpeg):

- **Patch-at-install (chosen).** The app only carries a ~5 KB script. The patch
  is guarded by the exact stock sha256/size of the pinned Wine Staging 11.20
  build: if the module doesn't match (e.g. a future Wine bump), the script
  refuses to touch it and exits `2`; the installer logs a warning and continues
  with the stock module instead of bricking the install. Re-deriving the patch
  for a new Wine only needs new offsets + hashes in this folder.
- **Shipped payload (rejected).** A pre-patched `winebus.so` in
  `Contents/Resources` would have to track the pinned Wine version *exactly*
  anyway (same hash guard, same re-derivation cost on every bump), while
  adding a ~70 KB binary to the app and a second copy of the module that can
  drift from the Wine tree actually installed.

`codesign -f -s -` re-signs the patched module, and the resulting signature
blob is **not byte-reproducible across macOS / Xcode CLT versions**. The patch
bytes themselves are deterministic, but the same patched module hashes to
`35f546ef…` on the dev machine and to `9d68b50f…` on a user machine (this
exact mismatch made an install fail at 47% with "手柄 HID 补丁校验失败" —
the whole-file-sha verification has since been removed).

**Verification is therefore byte-based, not hash-based.** A module counts as
patched iff:

1. all 6 patch sites (`0xadb`, `0xc87`, `0xd1e`, `0xc300`, `0xc340`,
   `0xc380`) contain exactly the expected patch bytes, and
2. its (ad-hoc) code signature verifies with `codesign --verify`.

`patch-winebus.sh` applies this check both before patching (to recognize an
already-patched module regardless of its machine-specific signature) and
after patching (restoring the stock module from the `.orig` backup on
mismatch). The installer (`EngineInstaller.applyWinebusPatch`) re-verifies
the same 6 patch sites in Swift after the script exits 0. The stock guard is
unchanged: a module that is neither patch-site-complete nor the exact pinned
stock sha256/size is refused (exit `2`, nothing modified).

## Wiring

- `NativeBridge/build-payload.sh` copies `patch-winebus.sh` into
  `Contents/Resources/XHaptics/` next to `prune-wine.sh`.
- `EngineInstaller.install()` runs it against
  `<Engine>/Wine/lib/wine/x86_64-unix/winebus.so` after any Wine tree
  (re)placement — including trees that were installed before this patch
  existed — and re-verifies the 6 patch sites as an install progress step.
  Exit `2` (unrecognized stock module) is a warning, not a failure.
- `WineFetcher` refuses Wine trees older than the pinned patch target so an
  unpatchable tree is re-downloaded instead of silently regressing.

## Harness test

```zsh
d=$(mktemp -d) && cp NativeBridge/winebus-patch/winebus-11.20-stock.so "$d/winebus.so"
zsh NativeBridge/winebus-patch/patch-winebus.sh "$d/winebus.so"        # → patched OK
zsh NativeBridge/winebus-patch/patch-winebus.sh "$d/winebus.so"        # → already patched
# The patched file's whole-file sha256 is machine-dependent (ad-hoc
# signature); verify the patch sites instead:
for off in 0xadb 0xc87 0xd1e 0xc300 0xc340 0xc380; do
  xxd -s $((off)) -l 4 -p "$d/winebus.so"
done
```
