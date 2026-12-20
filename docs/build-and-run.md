# Build and run

## Supply compatible components

The source build currently targets Apple Silicon macOS with Rosetta 2, an x86_64 Wine runtime, and a native OpenXR loader/runtime client built for x86_64. It uses Apple Clang, Python 3, zsh, ripgrep and MinGW's `x86_64-w64-mingw32-gcc` / `g++`. CMake is used for the independent source checks.

Supply these components separately:

| Variable | Required content |
| --- | --- |
| `DXMT_SOURCE_DIR` | DXMT checkout with `include/dxmt_native_interop.h`, `IDXMTNativeDevice2`, `IDXMTNativeDevice4`, and its native DirectX headers. Ordinary upstream DXMT releases may not expose these interfaces. |
| `MWXR_WINE_SDK` | Compatible Wine SDK: `bin/winebuild`, `include/wine/windows`, and `lib/wine/x86_64-windows` import libraries. |
| `MWXR_WINE_SOURCE` | Matching Wine source headers, including `include/wine/unixlib.h`. |
| `MWXR_WINE_RUNTIME` | x86_64 Wine runtime providing `lib/wine/x86_64-unix/ntdll.so` for linking. |
| `MWXR_NATIVE_LOADER` | x86_64 Khronos `libopenxr_loader.dylib`. |
| `OPENXR_SOURCE_DIR` | Khronos OpenXR-SDK checkout with `specification/registry/xr.xml` and `include/openxr`. |
| `VULKAN_HEADERS_DIR` | Directory containing `vulkan/` headers; defaults to `/opt/homebrew/include`. Needed to compile the included Vulkan adaptation even when launching D3D11 games. |

Useful source projects: [DXMT fork](https://github.com/NikNakk/dxmt), [OpenXR-SDK](https://github.com/KhronosGroup/OpenXR-SDK), [Wine](https://gitlab.winehq.org/wine/wine), [Monado fork](https://github.com/NikNakk/monado), and [xrizer fork](https://github.com/NikNakk/xrizer). Interface compatibility matters; there is no assertion that arbitrary current releases of these projects work together.

The initial extraction compiled against DXMT `8af1b577d3c5b95e63fe41081fbe647a9f5159cc` and OpenXR-SDK `f2448a8797c85814aa892efc1ab8707900fbcc78`, using an existing local Wine SDK/runtime. This is build evidence, not a fully pinned, reproducible dependency distribution.

## Build the bridge

```zsh
export DXMT_SOURCE_DIR="$HOME/src/dxmt"
export MWXR_WINE_SDK="$HOME/Applications/Wine-XR"
export MWXR_WINE_SOURCE="$HOME/src/wine"
export MWXR_WINE_RUNTIME="$MWXR_WINE_SDK"
export MWXR_NATIVE_LOADER="$HOME/Applications/OpenXR-x64/lib/libopenxr_loader.dylib"
export OPENXR_SOURCE_DIR="$HOME/src/OpenXR-SDK"
./scripts/build-in-process-gate.zsh
```

Output is `build-in-process/gate` (override with `MWXR_IN_PROCESS_BUILD`):

- `x86_64-windows/wineopenxr.dll`: Wine builtin PE module.
- `aarch64-unix/wineopenxr.so`: arm64 native module for FEX runners, built only when `MWXR_WINE_RUNTIME_ARM64` (a Wine runtime with `lib/wine/aarch64-unix/ntdll.so`, such as CrossOver Preview's `SharedSupport/CrossOver`) and `MWXR_NATIVE_LOADER_ARM64` (an arm64 Khronos loader) are set. FEX emulates the x86_64 PE module, so there is no arm64 PE build. See [CrossOver Preview with FEX](notproton.md#crossover-preview-with-fex).
- `x86_64-unix/wineopenxr.so`: x86_64 native module. Keep the external loader and Wine libraries at their linked locations; this developer build is not a relocatable binary package.
- `in_process_gate.exe`, `in_process_swapchain.exe`, Vulkan probes, and the Metal readback helper: diagnostic binaries.

The supplied Wine runtime must already have a compatible DXMT installed for D3D11 rendering. Building this project does not install DXMT, Monado, Wine or Rosetta.

## Install Windows Steam

Use the two helpers in the README. Supply a local official `SteamSetup.exe`, a Wine runtime, and an absolute, dedicated `MWXR_IN_PROCESS_PREFIX`. The installer initializes that prefix if needed, then runs the normal interactive installer. Sign-in stays inside Steam. No credentials are collected by these scripts.

The initial helper expects Steam's default `C:\Program Files (x86)\Steam` installation. Start Windows Steam in that prefix and leave it running while launching games. There are no bundled Steam patches or switches that disable its sandbox.

## Launch an OpenXR application

Start/configure the native runtime using its own tooling. With Monado, the service and x86_64 client must have matching IPC/build versions. This launcher does not install, restart or replace the native service.

```zsh
export MWXR_IN_PROCESS_WINE="$HOME/Applications/Wine-XR"
export MWXR_IN_PROCESS_PREFIX="$HOME/Library/Application Support/Threshold XR/WindowsPrefix"
export MWXR_NATIVE_RUNTIME_JSON="$HOME/Applications/Monado-x64/share/openxr/1/openxr_monado.json"
./scripts/run-in-process-openxr.zsh '/path/to/game.exe' [game arguments...]
```

The launcher copies the built bridge DLL into that prefix's `system32`, writes its Windows OpenXR runtime manifest, registers it under `HKLM\Software\Khronos\OpenXR\1`, and runs the application. The x86_64 native module remains in the build directory selected by `WINEDLLPATH`. Use a separate prefix when you need a different Windows OpenXR runtime.

## Launch an OpenVR application with xrizer

Supply an independently built Windows xrizer installation containing `bin/vrclient_x64.dll` and the Khronos Win64 `openxr_loader.dll`:

```zsh
export MWXR_XRIZER_ROOT="$HOME/Applications/xrizer-windows"
./scripts/run-openvr-game.zsh '/path/to/openvr-game.exe' [game arguments...]
```

Keep the game's original OpenVR loader. This helper sets `VR_OVERRIDE`, writes xrizer's OpenVR path registry in the dedicated prefix's user profiles, and uses the OpenXR launcher. The Windows OpenXR loader is copied into `system32`. OpenVR API coverage depends on xrizer and the game. This path does not require this project's deferred SteamVR driver.

## Optional rendering settings

`MWXR_CLIENT_COMPOSITOR=0|1` and `MWXR_VIEWPORT_SCALE_PERCENTAGE=1..200` set explicit per-launch overrides. Inherited native runtime values are otherwise preserved.

For a compatible Vulkan stack, set `MWXR_VULKAN=kosmickrisp` and `MWXR_KK_ROOT` to a directory with `lib/libvulkan.1.dylib` and `icd/kosmickrisp_x86_64.json`. Wine must expose the native Metal objects used by the Vulkan bridge; ordinary Wine builds need not do so.

Foveation is off unless requested. `MWXR_FOVEATION=fixed|gaze` (optionally `:OUTER[,CORE,EDGE[,STEP]]`) requires compatible runtime/graphics extensions and an explicitly selected `MWXR_FOVEATION_BUILD`. DXMT foveation also requires its runtime marker `share/mwxr-foveation-dxmt`; Vulkan foveation requires a compatible KosmicKrisp. These are advanced interfaces, not a promise of support for an arbitrary game. Do not enable them to establish a first baseline.

`MWXR_GAZE_FOVEATION_PROFILE=OUTER,CORE,EDGE[,STEP]` replaces the numbers of the gaze foveation profile while `MWXR_GAZE_FOVEATION` keeps it on, so a launcher can offer profiles.

`MWXR_SWAPCHAIN_WAIT_MIN_MS` (default 5000) lengthens a shorter `xrWaitSwapchainImage` timeout to that many milliseconds; `0` passes the application's timeout through. Some games, EXD among them, ask for a fraction of a second and quit on a timeout, which a first-use shader compile during a level load can exceed. Each wait that outlasts the application's own timeout is logged.

`MWXR_LOG_FILE` appends the bridge's messages, and the native runtime client's, to a file. A relative name is placed in `$STEAM_COMPAT_DATA_PATH` when that is set, so each Steam game gets its own. Use it when the game has no terminal, as under NotProton.

## Probe builds

`./scripts/build-graphics-interop-probe.zsh` uses `DXMT_SOURCE_DIR`, `MWXR_WINE_SDK` and `MWXR_WINE_SOURCE` to build the OpenXR-independent texture/fence probe. Run it only in an isolated test prefix with the matching Wine/DXMT runtime.
When the selected header declares `IDXMTNativeContext2`, the probe enables the same
DXMT interfaces as the bridge. With DXMT, look for both rate-map clear checks on
the private 2D texture. They exercise the frame and render-target interfaces with
null maps. Verify active map rendering and gaze accuracy separately. `in_process_swapchain.exe` verifies runtime-owned image readback and needs the built `wine_metal_probe` helper and a working native runtime. The native runtime may activate a headset when a probe connects; the source-only CMake checks do not connect to OpenXR.

### Experimental projection depth

Set `MWXR_DEPTH_LAYERS=1` in the Wine environment before instance creation.
The bridge exposes `XR_KHR_composition_layer_depth` only when the native runtime
also exposes it. The application must enable the extension and submit a depth
subimage on each projection view. xrizer can obtain it from OpenVR depth
submissions or, separately, experimental `DXMT_AUTO_DEPTH=1` capture.
Capture is heuristic. Verify eye assignment and clip distances before relying
on it. Enabling depth does not force application pacing or synthesis.

Rebuild the PE DLL and its matching Unix module together. For D3D11 use DXMT
with single-sample typeless depth imports in `ImportNativeTextureObject`.
Vulkan and D3D11 support the runtime's matching D32, D32S8 and D16 formats.
D24S8 is not converted. Use single-sample, single-mip depth swapchains with
depth/stencil attachment usage. Runtime Metal images retain their existing
ownership and release synchronization. Depth releases do not advance the
colour frame boundary or acquire a gaze rate map.

The gate build runs `depth_layer_test` with generated OpenXR types and a
stub runtime. It checks both format tables, extension gating, usage, reversed
clip planes, stereo indices and invalid chains. It does not exercise a game,
a real DXMT import or headset presentation. For live verification use an
isolated Wine prefix and check for depth swapchains in the bridge log and
projection-depth layers in Monado. A colour-only submission remains valid.

### Opt-in Vulkan depth capture

Use matching bridge and interop layer builds with `TXR_VK_AUTO_DEPTH=1`.
Explicit projection depth takes priority. The bridge consumes a stereo pair
atomically at frame end. Older bridge/layer combinations omit automatic depth.
The feature is experimental and assumes one active session. It does not
reconstruct the projection matrix or determine near/far planes from a texture.

Supported inputs include two distinct eye-sized depth targets submitted left
then right, a two-slice stereo array, or one double-width side-by-side target.
The layer looks for at least 16 draws in a cleared, stored depth pass at the
exact eye extent. It prefers an explicit depth resolve. It ignores transient
sources, multi-subpass render passes, imageless framebuffers and secondary
command buffer draws. It cannot infer eye identity from unrelated, unlabelled
passes. Right-first independent images and rendering for multiple concurrent
views require explicit depth. Reusing a single image slice, missing one eye,
or finding extra matching candidates causes colour-only fallback.

The layer never waits for the Vulkan queue to idle. The bridge converts depth
on the session queue after the colour producer wait. It calls release as soon
as the conversion is committed so Monado can queue its barrier immediately.
Before attaching depth or returning control to the producer, the bridge still
checks conversion completion and waits if necessary. This protects source
texture reuse even when release hands off a shared event asynchronously.

For matching single-sample Depth32Float inputs, the bridge requests transfer
destination usage when it creates the depth swapchain and copies both eyes
with one Metal blit encoder. If the runtime rejects that usage, the bridge
retries with the original attachment and sampled usage. The shader handles
other formats, swapchains created without transfer usage, and multisampling
without a supplied resolve (sample zero).

After building the in-process gate, run on a Metal GPU with

```sh
MTL_DEBUG_LAYER=1 build-in-process/gate/auto_depth_test
```

This test injects exported Metal textures into the layer and uses a stub
OpenXR runtime. It checks the real bridge shaders and stereo readbacks,
ambiguous frames, discarded stores, multiview, and failed release.
