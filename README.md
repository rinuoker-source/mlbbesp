# MLBBESP

Transparent Metal overlay for Mobile Legends (jailbroken iOS). Draws boxes / HP / snaplines
over enemy heroes with an in-game ImGui menu. Own render window — does not hook the game renderer.

## 1. Vendor Dear ImGui (only manual step)

From the project root:

```bash
git clone --depth 1 https://github.com/ocornut/imgui.git
```

The Makefile already points at `imgui/imgui*.cpp` and `imgui/backends/imgui_impl_metal.mm`.
Any recent ImGui (1.89+) works; it ships `AddMousePosEvent` / `AddMouseButtonEvent`.

## 2. Build + install (Theos)

```bash
export THEOS=~/theos
make clean package install     # add FINALPACKAGE=1 for a release .deb
```

For a rootless jailbreak add `THEOS_PACKAGE_SCHEME=rootless` to the make line.

## 3. In game

- Launch MLBB. ~4s after launch a floating **ESP** button appears top-left.
- Tap it to open/close the menu. Everything outside the button/menu passes through to the game.
- Menu: Enabled, Boxes, HP, Snaplines, Height / Box width sliders, colors, live entity + camera status.

## Reset device id + logout

Red button at the bottom of the menu (two-tap confirm). On confirm it:
- regenerates a persisted spoofed `identifierForVendor` + `advertisingIdentifier` (one reset = one new stable device id),
- deletes the app's keychain items and session cookies,
- restarts the game so it re-reads the new identity and shows a fresh login.

Honest limits — what this does NOT beat on its own:
- **Apple DeviceCheck / App Attest** are server-side per-device tokens signed by the Secure Enclave; userland hooks can't forge them. If MLBB attests the device that way, add a hook on `DCDevice generateTokenWithCompletionHandler:` to force the no-token path, or expect the HW ban to persist.
- **Shared keychain access groups** you don't belong to won't be cleared from this process.
- Any identifier the game derives natively and sends before our dylib loads could slip through.
If a reset doesn't take, dump what MLBB reads at login (keychain queries, file UUIDs, DeviceCheck) and widen the spoof to match.

## Tuning (not solvable from the dump)

- `off::UI_LAYER_BIT` — default Unity UI layer `1<<5`. If the UI camera leaks into the cache,
  read `get_cullingMask` of both cameras live and set the right bit. Worst-case fallback is `get_main`.
- `ENTITY_HEIGHT` / box width — cosmetic; positions from `m_vUnityCachePosition` are exact.
- Bundle id in `MLBBESP.plist` is `com.moonton.mobilelegends`; verify against your build and fix if needed.

## Baked offsets (from mlbb_dump.json, module UnityFramework)

ShowEntity: pos `0x2a0`, hp `0x1ac`, self `0x250`, sameCamp `0x2b1`, deadAnim `0x291`,
Unity_OnUpdate RVA `0x16dcb78`.
Camera: WorldToScreenPoint(Vector3) `0x22de44c`, (Vector3,eye) `0x22de2c0`,
get_cullingMask `0x22ddaf8`, get_main `0x22de668`.
