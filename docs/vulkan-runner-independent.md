# Vulkan without Wine patches (investigation)

The Vulkan route in [NotProton](notproton.md#vulkan-games) rebuilds six Wine modules from the runner's own CrossOver source: winevulkan exposes `VK_EXT_metal_objects`, and win32u loads KosmicKrisp through `MWXR_LIBVULKAN`. That needs the runner's source, which CrossOver Preview does not publish. This page records a route that leaves Wine unmodified: a Vulkan layer below Wine (`src/vulkan_layer`) that the bridge uses when it is active. The patched route stays as it is, and the bridge still uses it when the layer is absent.

Measured on 2026-12-09 on an Apple M5 with stock CrossOver 26.3.0.39832 and CrossOver Preview 27.0.0.41303-fex. Everything below ran on APFS clones of NotProton's runners; the runners themselves were not changed.

## Findings

**Wine loads whatever `libMoltenVK.dylib` sits beside win32u.so.** win32u opens the bare name `libMoltenVK.dylib` and takes only `vkGetInstanceProcAddr` and `vkGetDeviceProcAddr`; winemac checks for `vkCreateMetalSurfaceEXT`. dyld resolves the bare name through win32u.so's rpaths, and the first is `@loader_path/`, its own `<arch>-unix` folder, ahead of CrossOver's `lib64` (26.3) or `lib/<arch>` (Preview). NotProton variants already install into that folder. This held on 26.3, Preview's Rosetta half (x86_64 Wine) and Preview's FEX half (arm64 Wine running x86_64 code). Other routes are closed or weaker:

- `CX_LIBVULKAN` is honoured by 26.3 only with the wined3d backend, and Preview's win32u no longer has it.
- The Wine loaders use the hardened runtime without `allow-dyld-environment-variables`, so `DYLD_LIBRARY_PATH` is stripped. They do have `disable-library-validation`, so an ad hoc signed library loads.

**The Khronos loader can be that library.** Installed as `libMoltenVK.dylib`, the loader exports what Wine looks up, and `VK_DRIVER_FILES` (not a `DYLD_` variable, so it survives) chooses the driver: x86_64 or arm64 KosmicKrisp, or the runner's own MoltenVK. A MoltenVK manifest must not set `is_portability_driver`, since Wine does not ask for portability enumeration.

**A Vulkan layer below Wine can do the Metal interop.** Wine filters `VK_EXT_metal_objects` out of what Windows sees and drops `pNext` structures it does not know, but a layer loaded by that loader sees host objects only:

- `vkCreateDevice` enables `VK_EXT_metal_objects` on the host device when the driver offers it. Both KosmicKrisp and the runners' MoltenVK 1.2.10 do.
- `vkCreateImage` and `vkCreateSemaphore` recognise a marker that Wine copies verbatim (below), strip it, and chain `VkImportMetalIOSurfaceInfoEXT`, `VkImportMetalTextureInfoEXT` or `VkImportMetalSharedEventInfoEXT` for an object registered through the layer's own interface.

**MoltenVK's legacy calls are not needed.** The runners' MoltenVK exports `vkGetMTLTextureMVK`, `vkSetMTLTextureMVK`, `vkUseIOSurfaceMVK` and `vkGetIOSurfaceMVK`, but it also implements `VK_EXT_metal_objects` import and export, so the same layer serves stock MoltenVK and KosmicKrisp. MoltenVK cannot run KosmicKrisp's implicit foveation, so it is a compatibility backend only.

## Correlating Windows images with host images

The marker is chosen so that Wine passes it through without knowing it, and so that no Wine-private structure is read:

- **Images:** the last two entries of `VkImageFormatListCreateInfo::pViewFormats` are `0x54585231` (`TXR1`, not a valid `VkFormat`) and a token. The layer removes both for the call, so the driver sees the caller's own list (an empty list is valid).
- **Semaphores:** a timeline `initialValue` of `0x545852 << 40 | token`. The layer replaces it with the shared event's current value.

Both arrived intact on all three runners. The bridge's Unix half registers each Monado texture, and the session's shared event, with the layer and receives a token; the bridge's Windows half then creates the image or semaphore with it. Registration is by token, not by order, so concurrent swapchains on different threads do not mix. A token is claimed by one Vulkan object, and the layer holds the Metal object until that object is destroyed (or until the bridge drops an unused token after a failure). Tokens are never reused. The layer refuses a texture whose size or array length differs from the image's, so a stray marker fails instead of importing the wrong surface. When the marker was the only content of the format list, the layer unlinks the list for the call, as the application's device need not support format lists.

`VK_EXT_debug_utils` object names also reach the layer: a name set on a Windows image arrived on the matching host image on all three runners. Two limits make it a secondary channel. A name comes after creation, too late to choose an image's backing. And it needs the extension on the application's instance, which the bridge controls only with `XR_KHR_vulkan_enable2`. Wine passed the image handle through unchanged on 64-bit, but that is Wine's internal behaviour and nothing should depend on it.

The patched route matches the application's device by exporting its `MTLDevice` on the Windows side. The layer route uses `VkPhysicalDeviceIDProperties::deviceUUID`, which Wine passes through: the layer records each host device's UUID with its `MTLDevice` when a device is created on it, and the bridge's Unix half compares that device's `registryID` with Monado's. A Vulkan 1.0 instance cannot query the UUID; the layer then accepts only an unambiguous device.

The interface (`src/vulkan_layer/txr_interop_v1.h`, functions `txr_interop_v1_*` exported by the layer) is versioned on its own. The bridge's Unix half finds the layer among the loaded images, as it already finds KosmicKrisp for foveation, and uses it only once a Vulkan instance has been created through it. Otherwise the bridge keeps the patched route (`VK_EXT_metal_objects` from winevulkan), or reports `XR_ERROR_GRAPHICS_DEVICE_INVALID` on a runner whose winevulkan hides it. `MWXR_VULKAN_INTEROP=wine` keeps the patched route even with the layer present. With the layer, `xrGetVulkanDeviceExtensionsKHR` requires nothing, since the layer enables `VK_EXT_metal_objects` where the application cannot see it.

## OpenXR results

`tests/windows/openxr_vulkan_probe.cpp` runs a complete OpenXR Vulkan session against Monado through the bridge. It creates 1- and 2-layer swapchains, clears an acquired image, releases it, and copies it back to check every pixel (the application's own readback, for verification). `--bench 600` then renders 600 frames into a 2048×2048 two-layer swapchain. Each frame clears both layers, waits for a fence, releases, and submits a projection layer. The first 30 frames are excluded. Monado ran its simulated headset at 60 Hz, as no headset was connected.

Every run below passed all pixel checks with `XR_KHR_vulkan_enable2`. `XR_KHR_vulkan_enable` passed on stock 26.3, on Preview's FEX half and on the patched runner. The layer imported Monado's own `MTLTexture`s and `MTLSharedEvent`, and the bridge synchronised on the GPU (`sync=gpu-shared-event`).

| Runner | Route | Clear + fence | Release | Frame interval |
| --- | --- | --- | --- | --- |
| Patched 26.3 (Vulkan variant) | winevulkan | 1.07, 1.23 ms | 0.08 ms | 16.67 ms |
| Stock 26.3 (bridge and DXMT variants) | layer | 1.05, 1.07, 1.21 ms | 0.06–0.08 ms | 16.67 ms |
| Preview, Rosetta | layer | 0.98 ms | 0.08 ms | 16.68 ms |
| Preview, FEX | layer | 1.01, 0.99 ms | 0.07 ms | 16.66–16.69 ms |

One further patched-route run had a single 167 ms stall (average 4.18 ms) and is left out. The routes cost the same: the same images, the same synchronisation, and no per-frame work in the layer.

With `MWXR_GAZE_FOVEATION=1 MWXR_KK_FOVEATION=1 KK_IMPLICIT_FDM=auto`, the bridge found KosmicKrisp and sent its gaze profile for the 2048×2048 views on the layer route, as on the patched one. The probe only clears, so the foveated rendering itself was not exercised.

Without the layer on stock 26.3, the probe fails cleanly with `XR_ERROR_GRAPHICS_DEVICE_INVALID` at device selection.

## Synthetic measurements

`vkshare.exe` creates a 2048×2048 BGRA image and a timeline semaphore, then runs 600 frames of a GPU clear that signals the semaphore, timing submit-to-signal on the Windows side (first 10 frames excluded). The application never reads the image. In self-test mode the layer stands in for Monado: it creates the IOSurface and `MTLSharedEvent` itself, and after the objects are destroyed it reads one pixel (verification only). Every marked run ended with the expected pixel `0xff4080bf` and the event at 600.

| Runner | Driver | Plain | Marked | Image only | Event only |
| --- | --- | --- | --- | --- | --- |
| Patched 26.3 (Vulkan variant) | KosmicKrisp x86_64 | 0.34–0.36 ms | – | – | – |
| Stock 26.3 | KosmicKrisp x86_64 | 0.27–0.37 ms | 0.32–0.65 ms | 0.43–0.66 ms | 0.29–0.38 ms |
| Stock 26.3 | MoltenVK 1.2.10 | 0.37–0.39 ms | 0.40 ms | 0.63–0.66 ms | 0.27–0.39 ms |
| Preview, Rosetta | KosmicKrisp x86_64 | 0.27–0.36 ms | 0.33–0.68 ms | – | – |
| Preview, Rosetta | MoltenVK | – | 0.65 ms | – | – |
| Preview, FEX | KosmicKrisp arm64 | 0.28 ms | 0.35 ms | – | – |
| Preview, FEX | MoltenVK | – | 0.70 ms | – | – |

Ranges are over one to three runs of 600 frames. The added cost follows the IOSurface-backed image, not the shared-event semaphore: clearing a shared-storage IOSurface texture costs about 0.3 ms more than the driver's own private texture, on either driver. Monado's service swapchains are IOSurfaces with shared storage (`comp_metal_service_swapchain.m`), so the patched route renders into the same kind of image, as the OpenXR results above confirm.

KosmicKrisp logs `imported MTLSharedEvent belongs to another MTLDevice` for every imported event, on the patched route as well as the layer route; synchronisation is correct. Its check compares `event.device.registryID` with its own device's, but on macOS 27.2 `MTLSharedEvent.device` is nil even for an event made by `newSharedEvent` on the default device. The fork should skip the check when the event reports no device.

## Not yet covered

- **Packaging.** `tools/prepare_notproton.py` installs the route (see [NotProton](notproton.md#vulkan-games)), and the bridge's macOS releases carry the layer in `vulkan-layer`. A composition run on clones of the stock 26.3 and Preview runners, with only its variants laid over them and its plugin rows' environment, passed the probe on all three: 26.3, Preview Rosetta and Preview FEX. The bridge's two halves must come from the same build, since their interface changed.
- **A real game.** Only the probe has run. Foveated rendering on the layer route, and applications with several Vulkan devices or instances, are untested.
- **OpenGL through Zink: prototyped, not packaged.** xrizer hands an OpenGL game's eye textures to DXMT through Windows Zink's `wglExportMetalTextureMWXR`, which calls `vkExportMetalObjectsEXT`; stock winevulkan hides it. Vulkan 1.3 private data is the return channel instead: Zink sets `TXR_INTEROP_V1_EXPORT_TEXTURE_MARKER` as an image view's private data, the layer exports that view's `MTLTexture` on the host device and stores its id in place of the marker, and Zink reads it back. Without the layer the marker reads back and the export fails as before; Zink uses the channel only on Windows and only when `VK_EXT_metal_objects` is missing. `tests/windows/gl_metal_export_probe.c` cleared a 1024×512 texture through Zink on the released KosmicKrisp (`threshold-ci-86e91f84e1d0`) and exported it on stock 26.3, Preview Rosetta and Preview FEX. The layer's debug read of the texture's centre showed the cleared colour on all three. Zink reports OpenGL 2.1 on both routes, since KosmicKrisp lacks `VK_EXT_custom_border_color`; that limit is the driver's. The Zink change is on the Mesa fork's `zink-layer-export` branch. xrizer's DXMT import and a real OpenGL game are untested on this route.
- **A Windows Vulkan driver** (the Khronos Windows loader with our own PE driver and Unix thunks) would not depend on winevulkan at all, but it reimplements what winevulkan's generated thunks do, WoW64 included. It is only worth it if a future CrossOver stops loading `libMoltenVK.dylib` from beside win32u.
- **Host memory** (`VK_EXT_external_memory_host` with linear images) remains a fallback; nothing here needed it.

## Reproducing

`scripts/build-in-process-gate.zsh` builds the layer beside each architecture's `wineopenxr.so`, with its manifest. The OpenXR results came from a clone of a NotProton runner with the bridge's files replaced, the loader installed as `libMoltenVK.dylib`, and `VK_ADD_LAYER_PATH`, `VK_INSTANCE_LAYERS=VK_LAYER_TXR_metal_interop`, `VK_DRIVER_FILES` and `MWXR_NATIVE_RUNTIME_JSON` set. The synthetic fixtures run with:

```zsh
prototypes/vulkan-layer/run-matrix.zsh \
  ~/Library/Application\ Support/NotProton/runners/crossover-26.3.0.39832 x86_64 \
  /path/to/x86_64/libvulkan.1.dylib /path/to/kosmickrisp_x86_64.json plain image event marked named
```

It builds the layer (universal, with `TXR_LAYER_SELFTEST=1` standing in for Monado) and the fixtures (Win64, MinGW), clones the runner under `$WORK`, installs the loader as the clone's `libMoltenVK.dylib`, and runs the probe and the sharing fixture. For Preview's FEX half pass `aarch64`, an arm64 loader and an arm64 driver manifest.
