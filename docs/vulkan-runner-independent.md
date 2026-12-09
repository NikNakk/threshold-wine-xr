# Vulkan without Wine patches (investigation)

The Vulkan route in [NotProton](notproton.md#vulkan-games) rebuilds six Wine modules from the runner's own CrossOver source: winevulkan exposes `VK_EXT_metal_objects`, and win32u loads KosmicKrisp through `MWXR_LIBVULKAN`. That needs the runner's source, which CrossOver Preview does not publish. This page records a route that leaves Wine unmodified, with the prototype in `prototypes/vulkan-layer`. The patched route stays as it is.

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

Both arrived intact on all three runners. The token comes from the layer when the bridge's Unix half registers the Metal object; the bridge's Windows half then creates the image or semaphore with it. Registration is by token, not by order, so concurrent swapchains on different threads do not mix. A token is single-use and is released when its object is destroyed. The layer retains each Metal object until then. The registration should also record the expected extent, format and layer count, so a stray marker fails instead of importing the wrong surface.

`VK_EXT_debug_utils` object names also reach the layer: a name set on a Windows image arrived on the matching host image on all three runners. Two limits make it a secondary channel. A name comes after creation, too late to choose an image's backing. And it needs the extension on the application's instance, which the bridge controls only with `XR_KHR_vulkan_enable2`. Wine passed the image handle through unchanged on 64-bit, but that is Wine's internal behaviour and nothing should depend on it.

The device match the bridge makes today by exporting `MTLDevice` from the Windows side can use `VkPhysicalDeviceIDProperties::deviceUUID`, which Wine passes through: the layer records each host device's UUID with its `MTLDevice`.

The interface the bridge's Unix half uses (`txr_interop_v1_*`, exported by the layer) is versioned on its own. The bridge must check for it before using a marker. Without the layer the marker reaches the driver as an invalid format, so the bridge falls back to the patched route or reports that Vulkan is unavailable.

## Measurements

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

Ranges are over one to three runs of 600 frames. The added cost follows the IOSurface-backed image, not the shared-event semaphore: clearing a shared-storage IOSurface texture costs about 0.3 ms more than the driver's own private texture, on either driver. Monado's service swapchains are IOSurfaces with shared storage (`comp_metal_service_swapchain.m`), so the patched route renders into the same kind of image; the layer adds no per-frame work, since it intercepts only creation and destruction. A like-for-like XR comparison needs the full bridge on both routes.

KosmicKrisp logs `imported MTLSharedEvent belongs to another MTLDevice` for an event made from the very `MTLDevice` it exported; synchronisation was correct. Its check compares `event.device.registryID`, and should be fixed in the fork.

## Not yet covered

- **The real bridge.** The layer's Monado stand-in proves the import paths. The bridge still has to register Monado's textures and shared event through `txr_interop_v1`, create images with the marker, and match devices by UUID.
- **Foveation.** The production layer should import Monado's `MTLTexture` with `VkImportMetalTextureInfoEXT`, as the bridge does today, so KosmicKrisp sees the same objects its implicit foveation reads. Not tested.
- **OpenGL through Zink.** Windows Zink's `wglExportMetalTextureMWXR` calls `vkExportMetalObjectsEXT` through winevulkan (`zink_resource.c`), which stock Wine refuses. The same layer could export instead: Zink marks the images it allocates, and the layer records each host image's `MTLTexture` under the token for the bridge's Unix half. Wine's open merge request "opengl32: Just use Zink" builds Zink as Wine's own PE OpenGL; MetalSharp ships Zink beside its own WineMetalGL. Both would render through the same host Vulkan, and so through this layer.
- **A Windows Vulkan driver** (the Khronos Windows loader with our own PE driver and Unix thunks) would not depend on winevulkan at all, but it reimplements what winevulkan's generated thunks do, WoW64 included. It is only worth it if a future CrossOver stops loading `libMoltenVK.dylib` from beside win32u.
- **Host memory** (`VK_EXT_external_memory_host` with linear images) remains a fallback; nothing here needed it.

## Reproducing

```zsh
prototypes/vulkan-layer/run-matrix.zsh \
  ~/Library/Application\ Support/NotProton/runners/crossover-26.3.0.39832 x86_64 \
  /path/to/x86_64/libvulkan.1.dylib /path/to/kosmickrisp_x86_64.json plain image event marked named
```

It builds the layer (universal) and the fixtures (Win64, MinGW), clones the runner under `$WORK`, installs the loader as the clone's `libMoltenVK.dylib`, and runs the probe and the sharing fixture. For Preview's FEX half pass `aarch64`, an arm64 loader and an arm64 driver manifest.
