# NotProton (macOS Steam with CrossOver)

[NotProton](https://github.com/NotProtonNot/NotProton) runs Windows games from the macOS Steam client on CrossOver. In this setup NotProton owns Steam, the CrossOver runner and each game's prefix. The bridge adds only XR, through NotProton's own extension points:

| Piece | NotProton mechanism | Lands in |
| --- | --- | --- |
| `wineopenxr.dll`, `wineopenxr.so`, the x86_64 Khronos loader | runner variant `threshold-xr-bridge` | the runner's `lib/wine/x86_64-{windows,unix}` |
| DXMT with the native interop interfaces | runner variant `threshold-xr-dxmt` | the runner's `lib/dxmt` |
| Wine's Vulkan with Metal objects (optional) | runner variant `threshold-xr-vulkan` | the runner's `lib/wine` |
| KosmicKrisp for Vulkan games (optional) | plugin `NOTPROTON_THRESHOLD_XR_VULKAN` | `MWXR_LIBVULKAN`, `VK_DRIVER_FILES` |
| Runtime manifest and Win64 `openxr_loader.dll` | plugin `NOTPROTON_THRESHOLD_XR` (`stage`) | the prefix's `system32` |
| Runtime selection | the same plugin's `env` | `XR_RUNTIME_JSON` for the Windows loader, `MWXR_NATIVE_RUNTIME_JSON` for the native one |
| xrizer | plugin `NOTPROTON_THRESHOLD_XR_OPENVR` | `VR_OVERRIDE` |
| Client compositor, eye resolution | `NOTPROTON_ENV_` rows | `XRT_MACOS_CLIENT_COMPOSITOR`, `OXR_VIEWPORT_SCALE_PERCENTAGE` |

For game launches, NotProton writes the enabled OpenXR plugin's `XR_RUNTIME_JSON` to `HKLM\Software\Khronos\OpenXR\1\ActiveRuntime` in that game's Wine prefix. The Khronos Windows loader ignores `XR_RUNTIME_JSON` in Wine's elevated processes; `wineopenxr.so` then uses `MWXR_NATIVE_RUNTIME_JSON` for the native loader. NotProton leaves `ntdll` and `lsteamclient` alone, which it refuses to replace anyway.

## Requirements

- macOS with Python 3.9 or later and the Xcode command-line tools. Preparation uses `otool` and `install_name_tool` to inspect and relocate the supplied libraries.
- NotProton with a CrossOver runner set up. The default target is CrossOver 26.3 (`26.3.0.39832`, Wine 11.0) and its Rosetta tool `notproton-26.3`. CrossOver Preview with FEX is added with `--fex` (see [CrossOver Preview with FEX](#crossover-preview-with-fex)).
- A bridge built against the matching CrossOver Wine source, and the Threshold XR launch stack described in [managed profiles](managed-profiles.md): Monado's x86_64 client, Windows xrizer and both DXMT artifacts.

## Prepare and install

```zsh
python3 tools/prepare_notproton.py \
  --stack '/path/to/selected-launch-stack.json' \
  --bridge-build '/path/to/threshold-wine-xr/macos-x86_64' \
  --windows-loader '/path/to/threshold-wine-xr/windows-x86_64/openxr_loader.dll' \
  --output "$HOME/Library/Application Support/Threshold XR/NotProton/VERSION" \
  --install
```

The output is a new folder: the two variant trees, the staged files, a copy of xrizer, the descriptors and an inventory with hashes. `--install` copies `threshold-xr.conf` into NotProton's `plugins/` and `variants/` folders. It replaces only a file it wrote and refuses any other. Without `--install`, copy the files from `notproton/` yourself. Use `--crossover-build` and `--tool` (repeatable) for a different runner.

The variants are pinned to the build with `build =` because `wineopenxr.so` and `winemetal.so` are compiled against that build's Wine. The tool relocates its copy of `wineopenxr.so` for the runner: the Khronos loader goes beside it and `@loader_path` becomes its only rpath, so it finds the runner's own `ntdll.so`. Any other rpath, such as a development SDK's, would load a second `ntdll.so` into the game. A packaged bridge carries its loader in `lib/`. For a development build (`build-in-process/gate`), name the x86_64 loader it was linked against with `--native-loader`.

## CrossOver Preview with FEX

CrossOver Preview's FEX download is one runner build (`27.0.0.41303-fex`) that NotProton offers as two tools. `notproton-fex-41303` runs Wine as arm64 and emulates the game's x86_64 code with FEX. `notproton-fex-rosetta-41303` runs the same build's x86_64 Wine under Rosetta. With `--fex`, the composition serves both tools as well as the 26.3 tool. Pass the Preview's build and Rosetta tool as `--crossover-build` and `--tool` instead to serve only the Preview's two tools:

| Piece | Rosetta tools | FEX tool |
| --- | --- | --- |
| `wineopenxr.dll` | `x86_64-windows` | the same x86_64 DLL, also in `aarch64-windows`; FEX emulates it |
| `wineopenxr.so` and the Khronos loader | `x86_64-unix` | an arm64 build in `aarch64-unix` |
| Native runtime | `MWXR_NATIVE_RUNTIME_JSON` (Monado x86_64 client) | `MWXR_NATIVE_RUNTIME_JSON_ARM64` (Monado arm64 client) |
| DXMT | `x86_64-unix/winemetal.so` and x86_64 DLLs | an arm64 `winemetal.so` in `aarch64-unix`; ARM64EC DLLs if the stack has them, else the x86_64 DLLs |

NotProton puts only a variant's `aarch64-windows` DLLs into a FEX prefix's `system32`. That copy is x86_64, so Wine looks for the builtin in `x86_64-windows` and loads its Unix half from `aarch64-unix`. NotProton does the same for its own `lsteamclient.dll`.

`--fex` needs:

- The bridge's arm64 half: a release's `macos-arm64` package (`threshold-wine-xr/macos-arm64` in the stack), or `aarch64-unix/wineopenxr.so` in a development build. Build that by setting `MWXR_WINE_RUNTIME_ARM64` (the CrossOver Preview `SharedSupport/CrossOver` folder, for its arm64 `ntdll.so`) and `MWXR_NATIVE_LOADER_ARM64` for [the build script](build-and-run.md#build-the-bridge). Both halves must come from the same build, because the PE half and the Unix half share one call table. Release CI links the arm64 half against a stub of `ntdll.so` made from its Wine SDK's exports (`release/link_stub.py`); the runner's own `ntdll.so` serves it at load.
- An arm64 Khronos `libopenxr_loader.dylib`: `lib/` in the `macos-arm64` package, `lib/aarch64/` in a development build, or named with `--fex-native-loader`.
- `monado/macos-arm64` and `dxmt/macos-arm64` (`aarch64-unix/winemetal.so`) in the stack. `dxmt/windows-arm64ec` (`aarch64-windows/*.dll`) is optional.

The bridge and DXMT variants list both builds. The Vulkan variant stays pinned to 26.3, because it replaces Wine's own modules built from that source. The Vulkan and OpenGL rows are offered only for the base tools. The foveation rows reach the FEX tools only when the arm64 `winemetal.so` is a foveation build. Use `--fex-build` and `--fex-tool` (repeatable) for another Preview build.

## Win32 OpenXR

Reapply the Win32 stack in the updated Threshold XR app to regenerate the plugin.
The importer reads the bridge and DXMT from `windows-x86_64/i386-windows`
and accepts a separate legacy `dxmt/windows-i386` package. For OpenVR games,
xrizer also needs `bin/vrclient.dll` next to `bin/vrclient_x64.dll`.

With **OpenXR (Threshold XR)** enabled, NotProton's variants supply the
builtin DLLs. Its synchronous `prelaunch` hook checks the staged Win32
bridge and installs the Khronos loader in the game's `SysWOW64` directory.
The hook sets `ActiveRuntime` under `HKLM\Software\Khronos\OpenXR\1` only
when the selected view differs.

| Registry view | Manifest |
| --- | --- |
| 32-bit | `C:\wineopenxr32.json` |
| 64-bit | `C:\windows\system32\wineopenxr64.json` |

The Win32 files and registration persist in the prefix. Disabling the plugin
stops the hook from running. The hook refuses to replace unrelated or modified
Win32 files and writes diagnostics to the NotProton launch log. A failed
hook does not stop NotProton from launching the game. If the log reports a
stale bridge, check the active runner variants and regenerate the composition.

## Per game

In Steam, open the game's **Properties → Compatibility**, choose the NotProton tool, then scroll to the **Developer** section at the bottom of that page. It appears only while a NotProton tool is selected.

1. Its first two rows are dropdowns: in **OpenXR bridge Variant** pick **Threshold XR bridge**, and in **DXMT Variant** pick **Threshold XR DXMT**. They are separate from the graphics backend choice.
2. Choose DXMT as the graphics backend.
3. Turn on **OpenXR (Threshold XR)**, and **OpenVR through xrizer** for an OpenVR game.

Start the native runtime (for example the Monado service) before launching. The bridge's messages, and the Monado client's, go to `wineopenxr.log` in the game's compatdata folder (`steamapps/compatdata/APPID`), beside NotProton's own `notproton-run.log`. On builds that require manual selection, choose the variants before turning on the OpenXR row.

For a NotProton build that supports the plugin `variants` field, prepare with `--variants-field`. The OpenXR row selects the bridge and DXMT variants, and the Vulkan row selects the Vulkan variant. A conflicting hand-picked variant of the same group causes NotProton to skip the plugin.

## Per-game Wine fixes

Some games need a fixed Wine DLL. [release/game-fixes.json](../release/game-fixes.json) lists them. Each entry names its Steam app IDs, the Wine modules it replaces and the patches in [release/patches/wine](../release/patches/wine). The release workflow builds those modules from the pinned Wine source with the patches applied ([release/build-game-fixes.sh](../release/build-game-fixes.sh)) and ships them in the Windows half under `game-fixes/<id>/`. There are two builds:

- `x86_64-windows`, for Rosetta runners.
- `aarch64-windows` (ARM64X), for FEX runners, whose arm64 Wine reads builtin DLLs only from that folder. An x86_64 DLL there breaks Wine's own arm64 callers, such as msi and urlmon.

Threshold XR turns each entry into a runner variant offered only for its games: pick it in that game's **Developer** section. Google Earth VR (348250) needs `earth-vr-wininet`, which locks WinINet's child-handle lists. Without it the game crashes shortly after it starts streaming.

## Vulkan games

A Vulkan game's images reach the runtime through KosmicKrisp, which imports Monado's Metal objects. Wine has to let that through, in one of two ways.

**Unmodified Wine** ([Vulkan without Wine patches](vulkan-runner-independent.md)). Prepare with `--kosmickrisp` and a bridge that carries the Vulkan layer (`vulkan-layer` in its release, or `libVkLayer_txr_metal_interop.dylib` beside a development build's `wineopenxr.so`). This adds:

- The **Threshold XR Vulkan (unmodified Wine)** variant: the Khronos loader as `x86_64-unix/libMoltenVK.dylib`, which win32u opens before CrossOver's MoltenVK. No Wine module is replaced, so it serves 26.3 and the Preview alike. In a runner with this variant, Vulkan works only with the Vulkan row below, which names the driver.
- The layer, as one universal library with its manifest, in the composition's `vulkan-layer`.
- KosmicKrisp in the composition, and a **Vulkan through KosmicKrisp** row that sets `VK_DRIVER_FILES`, `VK_ADD_LAYER_PATH` and `VK_INSTANCE_LAYERS=VK_LAYER_TXR_metal_interop`.

With `--fex`, add `--kosmickrisp-arm64` (a KosmicKrisp `macos-arm64` package that also has `lib/libvulkan.1.dylib`) to serve the FEX tool too. The variant then also puts the arm64 loader in `aarch64-unix`, and `VK_DRIVER_FILES` lists both drivers; the loader skips the one of the other architecture.

**Rebuilt Wine.** Prepare also with `--vulkan-wine` to add:

- The **Threshold XR Vulkan** variant: `win32u.so`, `winemac.so`, `opengl32.so`, `winevulkan.so` and both `winevulkan.dll`, built together from the runner's own CrossOver source with only two changes. winevulkan exposes `VK_EXT_metal_objects` (`struct vulkan_device` grows, hence the set), and win32u loads the Vulkan library named by `MWXR_LIBVULKAN`, since CrossOver's `CX_LIBVULKAN` applies only with wined3d. They get CrossOver's search paths (`@loader_path/` and `lib64`). Like the others it is pinned to the build.
- `MWXR_LIBVULKAN` in the Vulkan row, naming KosmicKrisp's loader. Without the layer the row sets only that and `VK_DRIVER_FILES`.

This route serves only the 26.3 tool. OpenGL through Zink needs it only with a Zink that predates the layer's texture export. With both routes in one runner, the bridge uses the layer.

For a Vulkan game pick a Vulkan variant with the bridge variant, and turn on the OpenXR row and **Vulkan through KosmicKrisp**. An OpenVR game through xrizer also needs the DXMT variant and DXMT graphics: xrizer opens a short-lived D3D11 session before the game's first Vulkan frame, and only our DXMT can serve it. A native OpenXR Vulkan game needs neither. The Wine files come from `~/Code/wine-crossover/sources/wine-vulkan-variant` (branch `vulkan-metal-objects-26.3`), configured like the WoW64 build with CrossOver's library names (`libMoltenVK.dylib`, `libfreetype.dylib`) and stripped.

## OpenGL games

Wine's own OpenGL goes through Apple's CGL (OpenGL 4.1 at most) and cannot hand a frame to Metal. Prepare with `--zink` (a folder holding Mesa's Windows `opengl32.dll`, `libgallium_wgl.dll` and `libwinpthread-1.dll`, built with Zink and `wglExportMetalTextureMWXR`) to add an **OpenGL through Zink** row under the Vulkan row. It stages those files into the prefix's `system32`, loads them with `opengl32=n,b`, and sets `GALLIUM_DRIVER=zink`, so the game's OpenGL renders through Zink on KosmicKrisp. On a runner with unmodified Wine, Zink hands its images over through the bridge's Vulkan layer (Vulkan 1.3 private data), so the row works on the 26.3 and Preview tools without the Vulkan Wine build; the preparer refuses a Zink too old to do that unless the Vulkan Wine build is given. For an OpenVR game, xrizer exports each eye texture to DXMT and copies it into a D3D11 session, so pick the bridge, DXMT and Vulkan variants and DXMT graphics, and turn on the OpenXR, OpenVR, Vulkan and OpenGL rows.

With Foveated rendering on, the D3D11 session's lookup also publishes Monado's profile for the whole process (threshold-foveation 0.4), and KosmicKrisp, which sees no runtime image of its own here, foveates the game's multisampled eye targets from it. The row sets `KK_IMPLICIT_RUNTIME_FLIP=1`, as OpenGL images are bottom-up.

## Foveated rendering

When the DXMT variant is a foveation build (it reads `DXMT_STAY_WARPED`), the plugin gets a **Foveated rendering** row under the OpenXR row, with **Foveation centre** (fixed straight ahead), **Foveation strength** (smaller full-rate areas, `0.25,10,22` and `0.25,7,18`, which render fewer pixels and need well-calibrated gaze) and **Foveation falloff** (the Gaussian profile shapes) under it. The row sets what [the launcher's `MWXR_FOVEATION`](build-and-run.md#optional-rendering-settings) would: Monado's angular map provider (`MWXR_FOVEATION_PROVIDER=monado-angular`) with the worn PS VR2 profile `0.3,12,27`, and DXMT's stay-warped rate-map settings. `MWXR_FOVEATION` itself is read only by the launcher scripts, so it does nothing in a NotProton launch option.

It needs all three pieces from the same foveation line:

- DXMT from `integration/shared-foveation`, built against the runner's CrossOver Wine and threshold-foveation 0.2.1 or later, whose texture bindings every copy of the library in the game shares. The tool copies the `libthreshold_foveation` it links beside `winemetal.so` and drops the build's absolute rpath.
- A bridge with the Monado map provider (`monado-rate-maps`), built against that DXMT source so its Windows half gets DXMT foveation.
- A Monado service and x86_64 client from `integration/foveation-image-maps`, one build tag. Without `XR_META_foveation_eye_tracked` the bridge refuses the provider unless the centre is fixed, and the game then gets no OpenXR instance.

For a Vulkan game the same row works differently. The bridge applies the angular profile to each swapchain it creates (`xrUpdateSwapchainFB`), and Monado then binds a map and the per-eye profile on every image the game acquires, through threshold-foveation (0.3 or later). KosmicKrisp, prepared from `integration/kk-implicit-runtime-profiles` against that library, reads the profile from the images it imported (`KK_IMPLICIT_FDM=auto`, `MESA_KK_EXPERIMENTAL=fdm_rate`, both set by the row) and foveates the game's own multisampled eye targets, staying warped until the frame is copied out. **Single-sample eye targets** extends that to targets without multisampling, which The Talos Principle VR needs; [Foveated rendering in The Talos Principle VR](talos-foveation.md) records what that game showed and how to test it. The same driver path serves OpenGL through Zink and D3D12 through VKD3D. The DXMT settings in the row are ignored by a Vulkan game. A game whose OpenXR session runs in a separate helper process (a VR mod that renders in the game and submits from a helper, such as Black Mesa VR) gets the profile the same way: the row also sets `TF_PROCESS_PROFILE_SHARE`, so threshold-foveation (0.6 or later) shares the process profile Monado publishes in the helper with KosmicKrisp in the game.

## Limitations

- **Older stacks.** Without matching i386 DXMT DLLs the variant removes CrossOver's 32-bit DXMT DLLs, so 32-bit launchers use Wine's D3D11. The Win32 prelaunch hook is omitted when either the i386 bridge or DXMT is absent.
- **UEVR.** Use the Steam launch-option wrapper or run the injector by hand. Builds with companion support can start the injector from the plugin row. See [UEVR setup](uevr.md#with-notproton).
- **OpenVR through xrizer.** The OpenVR loader needs a runtime path file inside the prefix. The [Windows `VR_OVERRIDE` fix](https://github.com/NotProtonNot/NotProton/pull/333) makes the Steam helper write that file for the plugin's runtime and preserve the environment variable for the game.
- **Missing variant dropdowns.** Set `NOTPROTON_RUNNER_VARIANT=threshold-xr-bridge+threshold-xr-dxmt` before `%command%` in the game's Steam launch options. Append `+threshold-xr-vulkan` for the Vulkan variant.

## Tests

From the bridge checkout, run the descriptor and UEVR wrapper tests.

```sh
python3 -m unittest discover -s tests/launch -p test_notproton.py -v
python3 -m unittest discover -s tests/launch -p test_uevr_launch.py -v
```

Set `NOTPROTON_SOURCE` to a NotProton checkout to also test the generated descriptors against its launch-side parser. Set `NOTPROTON_VARIANTS_FIELD=1` when that checkout supports the plugin `variants` field.
