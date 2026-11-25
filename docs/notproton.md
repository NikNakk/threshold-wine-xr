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

No registry key is written: the Khronos Windows loader reads `XR_RUNTIME_JSON` before the registry, and `wineopenxr.so` replaces it for the native loader with `MWXR_NATIVE_RUNTIME_JSON`. Nothing replaces `ntdll` or `lsteamclient`, which NotProton refuses anyway.

## Requirements

- NotProton with a CrossOver runner set up. The default target is CrossOver 26.3 (`26.3.0.39832`, Wine 11.0) and its Rosetta tool `notproton-26.3`. The bridge's Unix side is x86_64, so FEX tools cannot load it; Rosetta tools of FEX builds (`notproton-fex-rosetta*`) can be named with `--tool`.
- A bridge built against the matching CrossOver Wine source, and the Threshold XR launch stack described in [managed profiles](managed-profiles.md): Monado's x86_64 client, Windows xrizer and both DXMT artifacts.

## Prepare and install

```zsh
python3 tools/prepare_notproton.py \
  --stack '/path/to/selected-launch-stack.json' \
  --bridge-build '/path/to/threshold-wine-xr/macos-x86_64' \
  --windows-loader '/path/to/threshold-wine-xr/windows-x86_64/openxr_loader.dll' \
  --output "$HOME/Library/Application Support/ThresholdXR/NotProton/VERSION" \
  --install
```

The output is a new folder: the two variant trees, the staged files, a copy of xrizer, the descriptors and an inventory with hashes. `--install` copies `threshold-xr.conf` into NotProton's `plugins/` and `variants/` folders. It replaces only a file it wrote and refuses any other. Without `--install`, copy the files from `notproton/` yourself. Use `--crossover-build` and `--tool` (repeatable) for a different runner.

The variants are pinned to the build with `build =` because `wineopenxr.so` and `winemetal.so` are compiled against that build's Wine. The tool relocates its copy of `wineopenxr.so` for the runner: the Khronos loader goes beside it and `@loader_path` becomes its only rpath, so it finds the runner's own `ntdll.so`. Any other rpath, such as a development SDK's, would load a second `ntdll.so` into the game. A packaged bridge carries its loader in `lib/`. For a development build (`build-in-process/gate`), name the x86_64 loader it was linked against with `--native-loader`.

## Per game

In Steam, open the game's **Properties → Compatibility**, choose the NotProton tool, then scroll to the **Developer** section at the bottom of that page. It appears only while a NotProton tool is selected.

1. Its first two rows are dropdowns: in **OpenXR bridge Variant** pick **Threshold XR bridge**, and in **DXMT Variant** pick **Threshold XR DXMT**. They are separate from the graphics backend choice.
2. Choose DXMT as the graphics backend.
3. Turn on **OpenXR (Threshold XR)**, and **OpenVR through xrizer** for an OpenVR game.

Start the native runtime (for example the Monado service) before launching. The bridge's messages, and the Monado client's, go to `wineopenxr.log` in the game's compatdata folder (`steamapps/compatdata/APPID`), beside NotProton's own `notproton-run.log`. Released NotProton cannot tie a plugin to a variant. If you turn on the plugin without choosing the variants, the game starts with no OpenXR runtime.

NotProton's `plugin-pt3` branch (not yet in a release) lets a plugin name the variants it needs, and adds them when the plugin is on. A conflicting hand-picked variant of the same group makes it skip the plugin, with a note in the panel. For that NotProton, prepare with `--variants-field`: the OpenXR row then brings the bridge and DXMT variants and the Vulkan row the Vulkan variant, so step 1 is unnecessary. Released NotProton 1.2.7 refuses a plugin record with that field, so leave it off otherwise.

## Vulkan games

A Vulkan game's images reach the runtime through KosmicKrisp, which can export Metal objects; CrossOver's MoltenVK cannot. Prepare with `--vulkan-wine` and `--kosmickrisp` to add:

- The **Threshold XR Vulkan** variant: `win32u.so`, `winemac.so`, `opengl32.so`, `winevulkan.so` and both `winevulkan.dll`, built together from the runner's own CrossOver source with only two changes. winevulkan exposes `VK_EXT_metal_objects` (`struct vulkan_device` grows, hence the set), and win32u loads the Vulkan library named by `MWXR_LIBVULKAN`, since CrossOver's `CX_LIBVULKAN` applies only with wined3d. They get CrossOver's search paths (`@loader_path/` and `lib64`). Like the others it is pinned to the build.
- A copy of KosmicKrisp (the Khronos loader, the driver and a manifest naming it relatively) in the composition, and a **Vulkan through KosmicKrisp** plugin row that points `MWXR_LIBVULKAN` and `VK_DRIVER_FILES` at it.

For a Vulkan game pick the Vulkan variant with the bridge variant, and turn on the OpenXR row and **Vulkan through KosmicKrisp**. An OpenVR game through xrizer also needs the DXMT variant and DXMT graphics: xrizer opens a short-lived D3D11 session before the game's first Vulkan frame, and only our DXMT can serve it. A native OpenXR Vulkan game needs neither. The Wine files come from `~/Code/wine-crossover/sources/wine-vulkan-variant` (branch `vulkan-metal-objects-26.3`), configured like the WoW64 build with CrossOver's library names (`libMoltenVK.dylib`, `libfreetype.dylib`) and stripped.

## OpenGL games

Wine's own OpenGL goes through Apple's CGL (OpenGL 4.1 at most) and cannot hand a frame to Metal. Prepare with `--zink` (a folder holding Mesa's Windows `opengl32.dll`, `libgallium_wgl.dll` and `libwinpthread-1.dll`, built with Zink and `wglExportMetalTextureMWXR`) to add an **OpenGL through Zink** row under the Vulkan row. It stages those files into the prefix's `system32`, loads them with `opengl32=n,b`, and sets `GALLIUM_DRIVER=zink`, so the game's OpenGL renders through Zink on KosmicKrisp. For an OpenVR game, xrizer exports each eye texture to DXMT and copies it into a D3D11 session, so pick the bridge, DXMT and Vulkan variants and DXMT graphics, and turn on the OpenXR, OpenVR, Vulkan and OpenGL rows.

With Foveated rendering on, the D3D11 session's lookup also publishes Monado's profile for the whole process (threshold-foveation 0.4), and KosmicKrisp, which sees no runtime image of its own here, foveates the game's multisampled eye targets from it. The row sets `KK_IMPLICIT_RUNTIME_FLIP=1`, as OpenGL images are bottom-up.

## Foveated rendering

When the DXMT variant is a foveation build (it reads `DXMT_STAY_WARPED`), the plugin gets a **Foveated rendering** row under the OpenXR row, with **Foveation centre** (fixed straight ahead), **Foveation strength** (smaller full-rate areas, `0.25,10,22` and `0.25,7,18`, which render fewer pixels and need well-calibrated gaze) and **Foveation falloff** (the Gaussian profile shapes) under it. The row sets what [the launcher's `MWXR_FOVEATION`](build-and-run.md#optional-rendering-settings) would: Monado's angular map provider (`MWXR_FOVEATION_PROVIDER=monado-angular`) with the worn PS VR2 profile `0.3,12,27`, and DXMT's stay-warped rate-map settings. `MWXR_FOVEATION` itself is read only by the launcher scripts, so it does nothing in a NotProton launch option.

It needs all three pieces from the same foveation line:

- DXMT from `integration/shared-foveation`, built against the runner's CrossOver Wine and threshold-foveation 0.2.1 or later, whose texture bindings every copy of the library in the game shares. The tool copies the `libthreshold_foveation` it links beside `winemetal.so` and drops the build's absolute rpath.
- A bridge with the Monado map provider (`monado-rate-maps`), built against that DXMT source so its Windows half gets DXMT foveation.
- A Monado service and x86_64 client from `integration/foveation-image-maps`, one build tag. Without `XR_META_foveation_eye_tracked` the bridge refuses the provider unless the centre is fixed, and the game then gets no OpenXR instance.

For a Vulkan game the same row works differently. The bridge applies the angular profile to each swapchain it creates (`xrUpdateSwapchainFB`), and Monado then binds a map and the per-eye profile on every image the game acquires, through threshold-foveation (0.3 or later). KosmicKrisp, prepared from `integration/kk-implicit-runtime-profiles` against that library, reads the profile from the images it imported (`KK_IMPLICIT_FDM=auto`, `MESA_KK_EXPERIMENTAL=fdm_rate`, both set by the row) and foveates the game's own multisampled eye targets, staying warped until the frame is copied out. **Single-sample eye targets** extends that to targets without multisampling, which The Talos Principle VR needs; [Foveated rendering in The Talos Principle VR](talos-foveation.md) records what that game showed and how to test it. The same driver path serves OpenGL through Zink and D3D12 through VKD3D. The DXMT settings in the row are ignored by a Vulkan game.

## Limitations

- **32-bit games.** `winemetal.so` serves both architectures' `winemetal.dll`, so the DXMT variant never leaves CrossOver's 32-bit DXMT beside it. With a `dxmt/windows-i386` artifact in the stack, its DLLs replace CrossOver's. Without one, the variant removes CrossOver's 32-bit DXMT DLLs, and 32-bit programs, such as launchers, use Wine's own D3D11. The bridge itself is 64-bit only: a 32-bit VR game has no OpenXR runtime.
- **UEVR.** NotProton cannot start a companion process yet, so UEVR is injected from outside the game, by a launch-option wrapper or by hand; see [UEVR](uevr.md#with-notproton).
- **Vulkan is new and not yet run.** Only the generated descriptors have been checked. The Vulkan VR games tried so far use OpenVR, which needs the fix below first. OpenGL games would also need Mesa's Zink `opengl32.dll` staged in the prefix.
- **OpenVR through xrizer needs a NotProton fix.** Valve's OpenVR loader uses `VR_OVERRIDE` only when the prefix has an `openvrpaths.vrpath`, and NotProton 1.2.7's Steam helper keeps Proton's OpenVR setup: with no host path file it deletes the prefix's file at every launch, and with one it clears `VR_OVERRIDE` and points the prefix at `C:\vrclient`, which NotProton prefixes lack. A proposed NotProton change (branch `openvr-windows-override`) makes the helper write the prefix's path file for a Windows `VR_OVERRIDE`, such as the plugin's, and keep it for the game.
- **No variant dropdowns in NotProton 1.2.7.** The panel's live plugin list is answered in the Steam client, which never learns the tools a variant fits, so the Developer section shows no variant rows. Until a fix lands, put `NOTPROTON_RUNNER_VARIANT=threshold-xr-bridge+threshold-xr-dxmt` before `%command%` in the game's launch options, which is what the dropdowns would write. `plugin-pt3` includes a fix.
- **Not yet validated** with a real Steam launch or headset. Only the generated descriptors have been checked, with NotProton's launch-side reader.
