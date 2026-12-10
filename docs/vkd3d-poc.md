# VKD3D, KosmicKrisp and Monado

The native D3D12 path exposes `XR_KHR_D3D12_enable` when `MWXR_D3D12=1`. The bridge imports each Monado-owned Metal texture into the game's VKD3D Vulkan device and wraps the same Vulkan image in an `ID3D12Resource`. On release the bridge signals and waits on a D3D12 fence on the game's queue before handing the texture back to Monado. This is a CPU wait for GPU completion. The frame stays in the shared texture throughout.

The experimental binding supports single-sampled, single-mip color swapchains, including stereo texture arrays. It exposes the DXGI color formats backed by the existing Metal formats. Use the WineD3D graphics backend in CrossOver or NotProton so Wine loads VKD3D and its compatible DXGI. CrossOver can otherwise load its D3DMetal DLL even with a builtin override.

## Native D3D12 setup

Apply [the VKD3D interop patch](../patches/wine-vkd3d-openxr.patch) to a Wine source tree matching the runner, in addition to the [Wine Vulkan changes](notproton.md#vulkan-games). In that Wine build directory, build `make dlls/d3d12/x86_64-windows/d3d12.dll`. The patch asks for `VK_EXT_metal_objects` on the VKD3D device when the experiment is enabled and exposes the two entry points the bridge uses to retrieve handles and wrap images. Rebuild both halves of the OpenXR bridge.

For a standalone run, install the patched `d3d12.dll` in a test runner's `lib/wine/x86_64-windows`. With Wine, Monado and KosmicKrisp selected as in [the build guide](build-and-run.md), run:

```zsh
export CX_GRAPHICS_BACKEND=wined3d
export MWXR_D3D12=1
export MWXR_WINEDLLOVERRIDES='d3d12,d3d12core,dxgi=b'
export MWXR_VULKAN=kosmickrisp MWXR_FOVEATION=off
./scripts/run-in-process-openxr.zsh "$PWD/build-in-process/gate/openxr_d3d12_probe.exe"
```

For NotProton, supply the patched DLL with `--d3d12-wine` when [preparing the composition](notproton.md#prepare-and-install). Select the bridge and Vulkan variants, the **WineD3D** graphics backend, and the **OpenXR (Threshold XR)**, **Vulkan through KosmicKrisp**, and **Direct3D 12 through VKD3D** rows.

The native probe submits six stereo frames on a four-image swapchain with the tested Monado build. It alternates red/green and blue/yellow between the two eyes. For pixel verification, set `MWXR_CAPTURE_DIR` to an existing directory and set `MWXR_CAPTURE_EVERY=1` and `MWXR_CAPTURE_MAX=6`. The bridge's diagnostic capture reads the Metal texture after release synchronization. Leave capture disabled for normal rendering.

On Apple Silicon with CrossOver 26.3.0.39832, Wine VKD3D, KosmicKrisp and Monado `4bdc82e50`, the native probe submitted all six frames through both the bridge and the standard Windows OpenXR loader. A check of the Metal captures matched all 49,152 pixels. The Vulkan-only and D3D12 readback/upload probes also passed on the same runner. The loader test registered the runtime manifest in the dedicated Wine prefix because the Windows loader ignores `XR_RUNTIME_JSON` when Wine gives the process an elevated token.

## Readback/upload control

The Win64 probe clears a 64×64 RGBA8 D3D12 render target to magenta through Wine's built-in VKD3D with KosmicKrisp selected. It waits for a D3D12 fence and verifies every pixel. It then uploads those bytes through Vulkan into Monado-owned Metal swapchain images imported by the Wine OpenXR bridge. It reads the images back into a separate buffer range, compares all pixels, and submits a stereo projection through `xrEndFrame`. The probe runs with both one-layer and two-layer swapchains.

This control binds its OpenXR session as Vulkan and transfers the D3D12 pixels through CPU staging. The Vulkan-to-Metal import shares the runtime's texture.

Build with [the in-process build instructions](build-and-run.md#build-the-bridge). Use a dedicated Wine prefix, a runner with the [Wine Vulkan variant](notproton.md#vulkan-games), an x86_64 KosmicKrisp loader and ICD, and a Monado x86_64 client compatible with the active service. A simulated HMD is sufficient. Disable foveation for the baseline.

```zsh
export MWXR_IN_PROCESS_WINE=/path/to/wine
export MWXR_IN_PROCESS_PREFIX=/path/to/dedicated/probe-prefix
export MWXR_NATIVE_RUNTIME_JSON=/path/to/x86_64/openxr_monado.json
export MWXR_VULKAN=kosmickrisp
export MWXR_KK_ROOT=/path/to/kosmickrisp
export MWXR_FOVEATION=off
export MWXR_WINEDLLOVERRIDES='d3d12,d3d12core,dxgi=b'
export CX_GRAPHICS_BACKEND=wined3d
./scripts/run-in-process-openxr.zsh \
  "$PWD/build-in-process/gate/openxr_vulkan_probe.exe" --d3d12 --vulkan2
```

Expect a D3D12 clear and fence readback pass, then a Vulkan2 swapchain pass for each layer count. Drop `--d3d12` to compare with the Vulkan-only clear. To diagnose just the producer, run the executable directly through Wine with `--d3d12-only`, a test `WINEPREFIX`, the same builtin `WINEDLLOVERRIDES`, and `MWXR_LIBVULKAN` and `VK_DRIVER_FILES` pointing to the KosmicKrisp loader and ICD. The CrossOver runner's raw Wine executable is `lib/wine/x86_64-unix/wine`.

## Local result

The producer and both swapchain variants passed on Apple Silicon with CrossOver 26.3.0.39832's built-in VKD3D, the patched Wine Vulkan variant, and the KosmicKrisp x86_64 build from the Talos work. Monado `4bdc82e50` ran the simulated compositor on arm64 with its matching x86_64 client. Both the D3D12/Vulkan2 probe and the Vulkan2 control returned successful frame submissions. The bridge reported a Vulkan fence/CPU wait for swapchain release. Physical headset output and presentation timing were outside this run.

When running a second Monado service alongside an installed one, isolate both the Unix socket with `XDG_RUNTIME_DIR` and the Mach service with `XRT_MACOS_METAL_IPC_SERVICE_NAME` on the client and service. Register the latter under `MachServices` in the temporary service's launch agent. Isolating just the Unix socket reproduced an IOSurface token ownership mismatch during swapchain import.

## EXD

**EXD - Extra Dimensional** (Steam app 3962020) ships `Utility/Launch_DX12_OpenXR.cmd`, which selects `-dx12 -vr -hmd=OpenXRHMD -EXDOpenXROnly -DisablePlugins=OculusOpenXR`. It also ships a DX11 OpenXR launcher for comparison. [Developer launch notes](https://steamcommunity.com/app/3962020/allnews/)

EXD requests an 8,192-entry timestamp pool during startup. The original KosmicKrisp driver attempted one Metal counter heap, which is limited to 4,096 entries on the test GPU. Apply [the timestamp heap patch](../patches/kosmickrisp-timestamp-heaps.patch) to the KosmicKrisp source and rebuild `src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib`. Use the rebuilt driver in the ICD selected for the game. Each Vulkan pool keeps a single result buffer, and the driver records and resolves timestamps through the corresponding Metal heap for each query index.

The regression probe verifies timestamp writes, GPU copies, host reads and resets across the 4,095–4,096 boundary in 4,097- and 8,192-entry pools. Set `MWXR_KK_ROOT` to the x86_64 loader and patched driver stack, then run:

```zsh
clang -arch x86_64 -I"${VULKAN_HEADERS_DIR:-/opt/homebrew/include}" \
  tests/native/vulkan_timestamp_pool.c "$MWXR_KK_ROOT/lib/libvulkan.1.dylib" \
  -Wl,-rpath,"$MWXR_KK_ROOT/lib" -o /tmp/mwxr-vulkan-timestamp-pool
VK_DRIVER_FILES="$MWXR_KK_ROOT/icd/kosmickrisp_x86_64.json" /tmp/mwxr-vulkan-timestamp-pool
```

On Apple M5, the original driver failed at pool creation and the patched build passed both cases. With the patch, EXD created a native D3D12 session and submitted a four-view projection from a shared color swapchain to the Monado simulator. The captured frames were black. One pipeline repeatedly failed because Metal rejected a vertex output declared as `uint4 [[position]]`.

The separate [vertex position patch](../patches/kosmickrisp-vertex-position-type.patch) preserves the floating-point position type during Metal shader generation. It changed the failing shader to a `float4` position with a bitcast of the original data, and the compilation error disappeared. Both quad-view and stereo EXD captures remained black. A D3D12 clear probe using EXD's packed sRGB swapchain layout matched all 40,960 captured pixels across five stereo frames. Wine VKD3D also logged a missing `dxilconv.dll` and incomplete depth-stencil handling. A rendered menu or level is still unverified.

### Eye output trace

In the stereo run, the final fragment shader drew directly into the imported 936×700 sRGB swapchain image. The trace saw no image copy, blit, resolve or buffer upload targeting that image. Capturing the exact descriptor entries used by the final draw showed nonzero RGB in both 468×700 HDR eye textures across eight sampled draws. The 234×350 auxiliary color input also contained nonzero values. All 12 unmodified swapchain captures were black.

Replacing only the final fragment shader's color assignment with magenta produced 314,478 magenta pixels after the first eye draw and 628,956 after both eyes. The known-color control also passed through the same readback path. A second shader override showed nonzero HDR samples and positive exposure in the shader itself. The shader's early black-output condition stayed false. The remaining investigation is downstream of those checks in the final color calculation, which samples a 3D color lookup texture and applies a display transfer function. The diagnostic driver and shader overrides were used in a separate test runner. The isolated simulator was stopped afterward.

### Talos session capture

The longer EXD stereo run used the original game shaders and ran for 164 seconds. All nine captured eye images were black, including the one at about 160 seconds. A separate trace reused the [Talos session marks](talos-foveation.md) to capture two Monado frames with matching KosmicKrisp render-target and shader records. Both marks were collected with foveation maps disabled and the original game shaders.

The final eye shader sampled a `32×32×32` `VK_FORMAT_A2B10G10R10_UNORM_PACK32` color lookup volume alongside the HDR and auxiliary eye inputs. The HDR and auxiliary inputs contained color. All 32,768 packed texels of the lookup volume were zero in every readback, across eight samples in each of two runs. The same Metal readback code recovered the expected packed color `0xe00003ff` from all 32,768 texels of a known-color volume in the same format on the same driver and GPU.

The lookup image had sampled, color-attachment, and transfer usage. The writer trace recorded no clear, copy, upload, or first color-attachment use for that image. Before the final eye draws, Metal repeatedly rejected a pipeline with rasterization disabled because its vertex shader returned a value, and VKD3D skipped the affected draws. The trace did not capture the intended LUT writer or establish a link to those skipped draws.

### Lookup texture writer

A follow-up trace logged Wine VKD3D's bound render targets before it discarded a draw. Nine failed draws targeted all 32 slices of the `32×32×32` lookup image. The Vulkan image handle matched the image KosmicKrisp logged for the eye shader's LUT binding. All eight readbacks in this run remained zero. The failed pipeline had vertex, geometry, and fragment stages with rasterizer discard disabled in Vulkan. The game submitted eye draws before the instrumented Wine build exited with status 3.

A standalone Vulkan probe on Apple M5 created the vertex and fragment pipeline on both drivers. The pinned driver reported `geometryShader=0`, so the probe skipped geometry pipeline creation on that driver. [MacLauncher KosmicKrisp MCLv15 x64](https://github.com/procrastinine/maclauncher-builds/releases/tag/maclauncher-kosmickrisp%2Fv27.0.0-devel-MCLv15%2Fx64) reported `geometryShader=1` and ran a geometry shader that routed a draw to slice 1 of a `32×32×32` image in EXD's LUT format. Readback matched all 32,768 texels, with 1,024 known-color texels on that slice and zero on the other 31 slices. The probe ran without Wine or OpenXR.

With the MacLauncher driver selected and the original Wine test runner restored, EXD exited during startup after creation of its 65,536-entry occlusion query pool failed. Wine VKD3D also reported that the driver did not expose `VK_EXT_metal_objects`, which the current shared-image bridge requires. Reusing geometry support in the current KK build would preserve its query and Metal-sharing paths. The game has yet to render a verified menu.

### Geometry shader backport

The [geometry shader patch](../patches/kosmickrisp-geometry-shaders.patch) backports the Mesa Poly series `9a40f0c6150` through `14f59d06388` to the XR driver at `0571f9e98cf`. It preserves the XR branch's tile shader variants, asynchronous graphics pipeline compilation, and shader cache handling. Apply it alongside the timestamp heap and vertex position patches, then rebuild the x64 driver and its native `mesa_clc`, `vtn_bindgen2`, and `kk_clc` tools from the same patched source. Using the tools from the prior build caused a crash reading serialized Poly shader code. The three patches pass `git apply --check` against `0571f9e98cf`.

The rebuilt driver on Apple M5 matched all 32,768 texels in the standalone 3D draw probe, including exactly 1,024 nonzero texels on the selected slice. It passed the 4,097- and 8,192-entry timestamp regression probes. It created the 65,536-entry occlusion pool using the XR branch's existing fallback, which reports objects visible when the pool exceeds the available Metal visibility slots.

The rebuilt driver matched all 40,960 pixels across five frames of the packed-sRGB D3D12 swapchain probe. With the same driver and original game shaders, EXD rendered its startup warning and reached its stereo title scene after about 29 seconds in the Monado simulator. Wine OpenXR reported zero-copy submission from the shared `936×700` D3D12 swapchain. The title scene was captured again after about 49 seconds. Menu input, gameplay, and physical headset output were outside this run.

### Cliff-wall flicker

The title scene shows intermittent black patches on the cliff and rocks. They are visible in the raw stereo swapchain capture before Monado composites the image. Launches requesting `r.AmbientOcclusionLevels=0`, `r.ContactShadows=0`, or `r.ShadowQuality=2` still showed the patches. The engine did not log the effective values of those launch-only [Unreal configuration overrides](https://dev.epicgames.com/community/learning/knowledge-base/EoDW/unreal-engine-change-ini-config-settings-and-cvars-without-updating-files).

The apparent improvement with `r.ShadowQuality=0` in the first run did not reproduce with the simulator pose fixed across both settings. A separate `r.PostProcessAAQuality=0` launch still showed speckling. The tests made no saved EXD configuration changes.

The first 80 traced Vulkan depth-stencil copies each transferred depth and stencil together between matching `VK_FORMAT_D32_SFLOAT_S8_UINT` images at mip and array layer zero, over a `310×466` region. Wine VKD3D's depth-stencil copy and subresource warnings were also present with dynamic shadows off. Those warnings have not been linked to the flicker.

Eleven readbacks of the `468×700` `R16G16B16A16_SFLOAT` eye texture bound to the final color shader showed the cliff patches before tone mapping. At texture coordinate `(63, 193)`, linear RGB was approximately `(0.095, 0.072, 0.063)` in the previous capture and exactly zero in the affected capture. The affected `32×40` patch had 473 texels with RGB below 0.003, compared with zero in the prior capture. No sampled components in that patch were NaN or infinite. The in-pass dump of the imported output read zero even while the normal swapchain capture contained the scene, so the two readback paths were evaluated separately.

The compute shader `643ba7e1` matches the output and temporal reactivity logic of [AMD's FSR 2 accumulation shader](https://raw.githubusercontent.com/GPUOpen-Effects/FidelityFX-FSR2/master/src/ffx-fsr2-api/shaders/ffx_fsr2_accumulate.h). The Vulkan descriptor trace identified its first output as a `465×698` `R16G16B16A16_SFLOAT` texture. The `468×700` image bound to the final color shader had a different Vulkan image handle and extent. The same FSR 2 dispatch continued to run after a launch override, a temporary local Engine.ini override, and an attempt to disable the plugin at launch. The test restored the original Engine.ini.

Direct readback immediately after the FSR 2 accumulation dispatch captured the black patches in that intermediate texture. Five of 31 captures contained near-zero RGB texels in the same left-cliff region. The most affected sample contained 354 such texels, with a visible black patch. The trace has yet to establish whether the current-frame color, depth, motion vectors, or history already contain the corruption ahead of the accumulation pass.
